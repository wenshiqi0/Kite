//! Client conversation commands over local SSH, including managed owners absent from Herdr.
use super::*;
use russh::keys::{PrivateKey, ssh_key::private::Ed25519Keypair};
use russh::server::{self, Auth, Msg, Session as ServerSession};
use russh::{Channel, ChannelId};
use serde_json::{Value, json};
use tokio::net::TcpListener;

const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
const NEW_THREAD: &str = "24681357-1234-1234-1234-123456789abc";
type OnTurn = Arc<Mutex<Option<Box<dyn FnOnce() + Send>>>>;
#[derive(Default)]
struct Secrets(Mutex<Option<Vec<u8>>>);
impl SecretStorage for Secrets {
    fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
        Ok(lock(&self.0).clone())
    }
    fn write(&self, _: &str, value: &[u8]) -> Result<(), String> {
        *lock(&self.0) = Some(value.to_vec());
        Ok(())
    }
}
struct ObserverSink;
impl Observer for ObserverSink {
    fn changed(&self, _: Snapshot) {}
}
#[derive(Clone, Copy, Default)]
enum DeletionReply {
    #[default]
    Remove,
    OwnerShared,
    StillPresent,
}
struct FixturePermission {
    id: &'static str,
    current: String,
    choices: &'static [&'static str],
}
struct Peer {
    agent: Value,
    providers: Arc<Mutex<Vec<providers::Provider>>>,
    catalog: Arc<Mutex<Value>>,
    deletion_reply: Arc<Mutex<DeletionReply>>,
    opened: Arc<Mutex<Value>>,
    seen: Arc<Mutex<Vec<Value>>>,
    exec_commands: Arc<Mutex<Vec<String>>>,
    on_turn: OnTurn,
    permission: Option<Arc<Mutex<FixturePermission>>>,
    channels: BTreeMap<ChannelId, (String, Vec<u8>)>,
    active: bool,
}
fn send(session: &mut ServerSession, channel: ChannelId, value: Value) -> Result<(), russh::Error> {
    session.data(channel, format!("{value}\n").into_bytes())
}
fn finish(
    session: &mut ServerSession,
    channel: ChannelId,
    value: Value,
) -> Result<(), russh::Error> {
    send(session, channel, value)?;
    close_exec(session, channel, 0)
}
fn finish_bytes(
    session: &mut ServerSession,
    channel: ChannelId,
    bytes: Vec<u8>,
) -> Result<(), russh::Error> {
    session.data(channel, bytes)?;
    close_exec(session, channel, 0)
}
fn gzip_json(value: &Value) -> Vec<u8> {
    use std::io::Write;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(format!("{value}\n").as_bytes()).unwrap();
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
        frame.extend(gzip_json(catalog));
    }
    frame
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
impl Peer {
    fn delete_session(
        &self,
        session: &mut ServerSession,
        channel: ChannelId,
        id: &str,
    ) -> Result<(), russh::Error> {
        let reply = *lock(&self.deletion_reply);
        if matches!(reply, DeletionReply::OwnerShared) {
            session.extended_data(channel, 1, b"session owner is shared\n".to_vec())?;
            return close_exec(session, channel, 1);
        }
        let mut catalog = lock(&self.catalog);
        let mut response = catalog.clone();
        let rows = response["sessions"].as_array_mut().unwrap();
        if matches!(reply, DeletionReply::StillPresent) {
            // A bad success response could also omit unrelated rows.
            rows.retain(|record| record["id"] == id);
            response["revision"] = json!(catalog["revision"].as_u64().unwrap() + 1);
            return finish(session, channel, response);
        }
        let count = rows.len();
        rows.retain(|record| record["id"] != id);
        if rows.len() != count {
            response["revision"] = json!(catalog["revision"].as_u64().unwrap() + 1);
            *catalog = response.clone();
        }
        finish(session, channel, response)
    }
}
impl server::Handler for Peer {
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
        lock(&self.exec_commands).push(command.clone());
        session.channel_success(channel)?;
        if command.ends_with("--version") {
            session.data(channel, b"hc 0.1.23\n".to_vec())?;
            return close_exec(session, channel, 0);
        }
        if command == "true" {
            return close_exec(session, channel, 0);
        }
        if command.ends_with("api-version") {
            return finish(
                session,
                channel,
                json!({"api":1,"backendProtocol":kite_agent::composer::BACKEND_PROTOCOL,"harnessApi":2,"terminalBridgeApi":2,"terminalBackend":"herdr_core"}),
            );
        }
        if command.contains("session-facts") {
            return finish_bytes(session, channel, gzip_json(&json!({"facts":[]})));
        }
        if command.contains(" resources") {
            return finish_bytes(
                session,
                channel,
                gzip_json(&json!(crate::resources::HostResources::default())),
            );
        }
        if command.starts_with("\"$HOME/.local/bin/kite-node\" notifications") {
            return finish(
                session,
                channel,
                json!({"version":1,"node_id":"fixture","cursor":"","events":[]}),
            );
        }
        if command.contains("session-open") {
            let agent = lock(&self.opened).clone();
            if let Some(details) = agent["startup_error"].as_str() {
                session.extended_data(channel, 1, details.as_bytes().to_vec())?;
                return close_exec(session, channel, 1);
            }
            if let Some(wire) = agent.get("wire_response") {
                return finish(session, channel, wire.clone());
            }
            let mut catalog = lock(&self.catalog).clone();
            let id = command
                .split("session-open --id '")
                .nth(1)
                .and_then(|rest| rest.split('\'').next())
                .unwrap_or("opened-session");
            let rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
            catalog["revision"] = json!(rev);
            let record = catalog["sessions"]
                .as_array_mut()
                .and_then(|rows| rows.iter_mut().find(|r| r["id"].as_str() == Some(id)))
                .map(|r| {
                    r["archived"] = json!(false);
                    if let Some(pane) = agent["pane_id"].as_str() {
                        r["pane_id"] = json!(pane);
                        r["terminal_id"] = json!(agent["terminal_id"].as_str().unwrap_or(pane));
                        r["workspace_id"] = json!(agent["workspace_id"].as_str().unwrap_or(""));
                    }
                    if r["reference"].is_null() && !agent["agent_session"].is_null() {
                        r["reference"] = agent["agent_session"].clone();
                    }
                    r.clone()
                })
                .unwrap_or_else(|| {
                    let mut draft = serde_json::to_value(kite_agent::sessions::Record::draft(
                        id.into(),
                        agent["agent"].as_str().unwrap_or("codex").into(),
                        "Opened".into(),
                        None,
                        1,
                    ))
                    .unwrap();
                    draft["pane_id"] = agent["pane_id"].clone();
                    draft["terminal_id"] = agent["terminal_id"].clone();
                    draft["workspace_id"] = agent["workspace_id"].clone();
                    draft["reference"] = agent["agent_session"].clone();
                    draft
                });
            *lock(&self.catalog) = catalog;
            return finish(
                session,
                channel,
                json!({"agent": agent, "record": record, "revision": rev}),
            );
        }
        if command.contains("catalog-watch") {
            use std::io::Write;
            let encode_frame = |frame: Value| -> Vec<u8> {
                let mut gzip =
                    flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                gzip.write_all(frame.to_string().as_bytes()).unwrap();
                let bytes = gzip.finish().unwrap();
                let mut wire = (bytes.len() as u32).to_be_bytes().to_vec();
                wire.extend_from_slice(&bytes);
                wire
            };
            let initial_catalog = lock(&self.catalog).clone();
            let initial_rev = initial_catalog["revision"].as_u64().unwrap_or(1);
            let managed = self.agent["agent"]
                .as_str()
                .is_some_and(providers::harness_owner);
            let providers = lock(&self.providers).clone();
            let frames = [
                json!({
                    "stamp": format!("{initial_rev:064x}"),
                    "revision": initial_rev,
                    "now_ms": initial_catalog["now_ms"],
                    "changed": initial_catalog["sessions"],
                }),
                json!({
                    "workspace": {
                        "topic": "inventory",
                        "value": {
                            "terminal": if managed { vec![] } else { vec![self.agent.clone()] },
                            "agents": if managed { vec![self.agent.clone()] } else { vec![] },
                            "providers": providers
                        }
                    }
                }),
            ];
            for frame in frames {
                session.data(channel, encode_frame(frame))?;
            }
            let handle = session.handle();
            let shared_catalog = self.catalog.clone();
            tokio::spawn(async move {
                let mut last = initial_catalog;
                loop {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    let current = lock(&shared_catalog).clone();
                    if current != last {
                        let rev = current["revision"].as_u64().unwrap_or(1);
                        let frame = json!({
                            "stamp": format!("{rev:064x}"),
                            "revision": rev,
                            "now_ms": current["now_ms"],
                            "changed": current["sessions"],
                        });
                        if handle.data(channel, encode_frame(frame)).await.is_err() {
                            break;
                        }
                        last = current;
                    }
                }
            });
            self.channels.insert(channel, (command, vec![]));
            return Ok(());
        }
        if command.contains("catalog-read") {
            let catalog = lock(&self.catalog).clone();
            return finish_bytes(session, channel, encode_catalog_read(&command, &catalog));
        }
        if command.contains("catalog-archive") {
            let id = command
                .split("catalog-archive --id '")
                .nth(1)
                .and_then(|rest| rest.split('\'').next())
                .unwrap_or("");
            let archived = command.contains("--archived true");
            let mut catalog = lock(&self.catalog).clone();
            let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
            let updated = catalog["sessions"]
                .as_array_mut()
                .and_then(|rows| rows.iter_mut().find(|r| r["id"].as_str() == Some(id)))
                .map(|row| {
                    row["archived"] = json!(archived);
                    row.clone()
                });
            if let Some(record) = updated {
                catalog["revision"] = json!(next_rev);
                *lock(&self.catalog) = catalog;
                return finish(
                    session,
                    channel,
                    json!({"record": record, "revision": next_rev}),
                );
            }
            return finish(session, channel, Value::Null);
        }
        if let Some(id) = command
            .strip_prefix("\"$HOME/.local/bin/kite-node\" backend session-delete --id '")
            .and_then(|args| args.strip_suffix("' --terminal-path '/fixture/herdr-core'"))
        {
            return self.delete_session(session, channel, id);
        }
        if command.contains("backend history ") {
            session.data(channel, b"kite-history-pending-v1\n".to_vec())?;
            return close_exec(session, channel, 0);
        }
        if command.ends_with("harness-scan") {
            let managed = self.agent["agent"]
                .as_str()
                .is_some_and(providers::harness_owner);
            let providers = lock(&self.providers).clone();
            return finish(
                session,
                channel,
                json!({"providers":providers,"agents":if managed {vec![self.agent.clone()]} else {vec![]}}),
            );
        }
        assert!(
            command == "/bin/sh -s"
                || command.contains("terminal-api")
                || command.contains("proxy --pane")
                || command.contains("session-create-open")
                || command.contains("catalog-note")
                || command.ends_with("catalog-write"),
            "unexpected command {command}"
        );
        self.channels.insert(channel, (command, vec![]));
        Ok(())
    }
    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let (command, buffer) = self.channels.get_mut(&channel).unwrap();
        if command == "/bin/sh -s" {
            session.data(
                channel,
                b"path=/fixture/herdr-core\ncapability=herdr-core-cli-v1\nversion=fixture\n"
                    .to_vec(),
            )?;
            return close_exec(session, channel, 0);
        }
        buffer.extend_from_slice(data);
        if command.contains("catalog-watch") {
            return Ok(());
        }
        if command.contains("catalog-note") {
            if let Ok(req) = serde_json::from_slice::<Value>(buffer) {
                let id = command
                    .split("catalog-note --id '")
                    .nth(1)
                    .and_then(|rest| rest.split('\'').next())
                    .unwrap_or("");
                let mut catalog = lock(&self.catalog).clone();
                let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                let updated = catalog["sessions"]
                    .as_array_mut()
                    .and_then(|rows| rows.iter_mut().find(|r| r["id"].as_str() == Some(id)))
                    .map(|row| {
                        if let Some(preview) = req["preview"].as_str() {
                            row["preview"] = json!(preview);
                        }
                        if req["activity"].as_bool() == Some(true) {
                            let prev = row["updated_ms"].as_i64().unwrap_or(0);
                            let now_ms = std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .unwrap()
                                .as_millis() as i64;
                            row["updated_ms"] = json!(prev.max(now_ms));
                        }
                        if let Some(title) = req["title"].as_str()
                            && row["automatic_title"].as_bool().unwrap_or(false)
                            && row["title"] == ""
                        {
                            row["title"] = json!(title);
                        }
                        row.clone()
                    });
                if let Some(record) = updated {
                    catalog["revision"] = json!(next_rev);
                    *lock(&self.catalog) = catalog;
                    return finish(
                        session,
                        channel,
                        json!({"record": record, "revision": next_rev}),
                    );
                }
                return finish(session, channel, Value::Null);
            }
            return Ok(());
        }
        if command.ends_with("catalog-write") {
            if let Ok(mut catalog) = serde_json::from_slice::<Value>(buffer) {
                catalog["revision"] = json!(catalog["revision"].as_u64().unwrap() + 1);
                *lock(&self.catalog) = catalog.clone();
                return finish(session, channel, catalog);
            }
            return Ok(());
        }
        if command.contains("session-create-open") {
            if let Ok(req) = serde_json::from_slice::<Value>(buffer) {
                let id = req["id"].as_str().unwrap().to_string();
                let provider = req["provider"].as_str().unwrap().to_string();
                let title = req["title"].as_str().unwrap_or("").to_string();
                let cwd = req["cwd"].as_str().map(str::to_owned);
                let mut catalog = lock(&self.catalog).clone();
                let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                catalog["revision"] = json!(next_rev);
                let mut draft =
                    kite_agent::sessions::Record::draft(id.clone(), provider, title, cwd, 10);
                let opened = lock(&self.opened).clone();
                if let Some(fail_msg) = opened.get("fail_message").and_then(Value::as_str) {
                    catalog["sessions"]
                        .as_array_mut()
                        .unwrap()
                        .push(serde_json::to_value(&draft).unwrap());
                    *lock(&self.catalog) = catalog;
                    session.extended_data(channel, 1, fail_msg.as_bytes().to_vec())?;
                    return close_exec(session, channel, 1);
                }
                let mut agent = if opened.get("agent").is_some_and(Value::is_object) {
                    opened["agent"].clone()
                } else if opened.get("terminal_id").is_some() {
                    opened.clone()
                } else {
                    self.agent.clone()
                };
                if let Some(pane) = agent["pane_id"].as_str() {
                    draft.pane_id = pane.to_string();
                    draft.terminal_id = agent["terminal_id"].as_str().unwrap_or(pane).to_string();
                    draft.workspace_id = agent["workspace_id"].as_str().unwrap_or("").to_string();
                }
                if let Some(reference) = agent.get("agent_session").filter(|v| !v.is_null()) {
                    draft.reference = serde_json::from_value(reference.clone()).ok();
                }
                agent["agent"] = json!(draft.provider);
                catalog["sessions"]
                    .as_array_mut()
                    .unwrap()
                    .push(serde_json::to_value(&draft).unwrap());
                *lock(&self.catalog) = catalog;
                return finish(
                    session,
                    channel,
                    json!({
                        "agent": agent,
                        "record": draft,
                        "revision": next_rev
                    }),
                );
            }
            return Ok(());
        }
        while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
            let line: Vec<_> = buffer.drain(..=end).collect();
            let request: Value = serde_json::from_slice(&line).unwrap();
            lock(&self.seen).push(request.clone());
            if command.contains("terminal-api") {
                let herdr = self.agent["agent"] == "codex";
                let result = match request["method"].as_str().unwrap() {
                    "ping" => json!({"type":"pong","version":"fixture"}),
                    "agent.read" => {
                        return finish(
                            session,
                            channel,
                            json!({"id":request["id"],"error":{"code":"unavailable","message":"screen read failed"}}),
                        );
                    }
                    "agent.list" => {
                        json!({"type":"agent_list","agents":if herdr {vec![self.agent.clone()]} else {vec![]}})
                    }
                    method => panic!("unexpected Herdr request {method}"),
                };
                return finish(
                    session,
                    channel,
                    json!({"id":request["id"],"result":result}),
                );
            }
            if request.get("method").is_none() {
                send(
                    session,
                    channel,
                    json!({"method":"serverRequest/resolved","params":{"threadId":THREAD,"requestId":request["id"]}}),
                )?;
                continue;
            }
            let codex_permissions = self.agent["agent"] == "codex" && self.permission.is_some();
            let result = match request["method"].as_str().unwrap() {
                "initialize" if codex_permissions => json!({"userAgent":"codex-app-server"}),
                "initialize" => json!({"serverInfo":{"name":"kite-harness"}}),
                "initialized" => continue,
                "model/list" => {
                    let model = json!({"model":"fixture","displayName":"Fixture","description":"","hidden":false,"isDefault":true,"defaultReasoningEffort":"high","supportedReasoningEfforts":[{"reasoningEffort":"high","description":"High"}],"inputModalities":["text"]});
                    let mut models = vec![model.clone()];
                    if self.agent["agent"] == "codex" {
                        let fast = json!({"id":"priority","name":"Fast","description":"Faster"});
                        models[0]["serviceTiers"] = json!([
                            fast,
                            {"id":"ultrafast","name":"Ultrafast","description":"Fastest"}
                        ]);
                        let alternative = |id: &str| {
                            let mut model = model.clone();
                            model["model"] = json!(id);
                            model["isDefault"] = json!(false);
                            model
                        };
                        let mut fast_only = alternative("fast-only");
                        fast_only["serviceTiers"] = json!([fast]);
                        fast_only["supportedReasoningEfforts"]
                            .as_array_mut()
                            .unwrap()
                            .push(json!({"reasoningEffort":"max","description":"Maximum"}));
                        models.extend([fast_only, alternative("standard-only")]);
                    }
                    json!({"data":models,"nextCursor":null})
                }
                "thread/loaded/list" => json!({"data":[THREAD, NEW_THREAD]}),
                "configRequirements/read" if codex_permissions => {
                    json!({"requirements":{"allowedApprovalPolicies":["untrusted","on-request","never"]}})
                }
                "config/read" if codex_permissions => {
                    json!({"config":{"model":"fixture","model_reasoning_effort":"high","approval_policy":"on-request"}})
                }
                "config/read" => {
                    let mut config = json!({"config":{"model":"fixture","model_reasoning_effort":"high","session_settings":[{"id":"approval_mode","name":"Tool approval","currentValue":"ask","options":[{"value":"ask","name":"Ask"},{"value":"risk","name":"Risk"},{"value":"bypass","name":"Allow"}]}]}});
                    if let Some(permission) = &self.permission {
                        let permission = lock(permission);
                        let options: Vec<_> = permission
                            .choices
                            .iter()
                            .map(|value| json!({"value":value,"name":value}))
                            .collect();
                        config["config"]["session_settings"] = json!([{
                            "id":permission.id,"name":"Tool approval",
                            "currentValue":permission.current,"options":options,
                        }]);
                    }
                    config
                }
                "thread/resume" if self.permission.is_some() => {
                    let mut result = json!({"thread":{"id":THREAD,"status":{"type":"idle"}}});
                    if codex_permissions && let Some(permission) = &self.permission {
                        result["approvalPolicy"] = json!(lock(permission).current);
                    }
                    result
                }
                "thread/resume" if request["params"]["threadId"] == NEW_THREAD => {
                    json!({"thread":{"id":NEW_THREAD,"status":{"type":"idle"}}})
                }
                "thread/resume" => {
                    send(
                        session,
                        channel,
                        json!({"id":"permission-1","method":"item/commandExecution/requestApproval","params":{"threadId":THREAD,"turnId":"turn-1","toolName":"bash","command":"df -h\nfree -h","cwd":"/owned","availableDecisions":["accept","decline"]}}),
                    )?;
                    json!({"thread":{"id":THREAD,"status":{"type":"active"}}})
                }
                "turn/start" => {
                    if let Some(permission) = &self.permission {
                        let mut permission = lock(permission);
                        let params = &request["params"];
                        let value = if codex_permissions {
                            &params["approvalPolicy"]
                        } else {
                            &params["sessionSettings"][permission.id]
                        };
                        if let Some(value) = value.as_str() {
                            assert!(permission.choices.contains(&value));
                            permission.current = value.to_owned();
                        }
                    }
                    let callback = lock(&self.on_turn).take();
                    if let Some(callback) = callback {
                        callback();
                    }
                    json!({"turn":{"id":"turn-2","status":"inProgress"}})
                }
                "thread/turns/list" => {
                    json!({"data":if self.active { vec![json!({"id":"turn-1","status":"inProgress"})] } else { vec![] },"nextCursor":null})
                }
                "fixture/resolved" => {
                    send(
                        session,
                        channel,
                        json!({"method":"serverRequest/resolved","params":{"threadId":THREAD,"requestId":"permission-1"}}),
                    )?;
                    json!({})
                }
                "fixture/complete" => {
                    self.active = false;
                    send(
                        session,
                        channel,
                        json!({"method":"turn/completed","params":{"threadId":THREAD,"turn":{"id":"turn-1","status":"completed"}}}),
                    )?;
                    json!({})
                }
                "fixture/notify" => {
                    send(session, channel, request["params"].clone())?;
                    json!({})
                }
                "fixture/close" => {
                    send(session, channel, json!({"id":request["id"],"result":{}}))?;
                    return close_exec(session, channel, 0);
                }
                "turn/interrupt" => {
                    assert_eq!(
                        request["params"],
                        json!({"threadId":THREAD,"turnId":"turn-1"})
                    );
                    assert!(self.active);
                    self.active = false;
                    send(
                        session,
                        channel,
                        json!({"method":"turn/completed","params":{"threadId":THREAD,"turn":{"id":"turn-1","status":"interrupted"}}}),
                    )?;
                    json!({})
                }
                method => panic!("unexpected native request {method}"),
            };
            send(
                session,
                channel,
                json!({"id":request["id"],"result":result}),
            )?;
        }
        Ok(())
    }
}

pub(super) struct Fixture {
    pub(super) core: Arc<AppCore>,
    client: Arc<ChatClient>,
    agent: Agent,
    providers: Arc<Mutex<Vec<providers::Provider>>>,
    catalog: Arc<Mutex<Value>>,
    deletion_reply: Arc<Mutex<DeletionReply>>,
    opened: Arc<Mutex<Value>>,
    connection: Arc<Connected>,
    seen: Arc<Mutex<Vec<Value>>>,
    exec_commands: Arc<Mutex<Vec<String>>>,
    on_turn: OnTurn,
    ssh: Arc<Session>,
    listener: JoinHandle<()>,
    _directory: tempfile::TempDir,
}
impl Fixture {
    pub(super) async fn start(provider: &str) -> Self {
        Self::start_with_permission(provider, None).await
    }

    async fn start_with_permission(
        provider: &str,
        permission: Option<Arc<Mutex<FixturePermission>>>,
    ) -> Self {
        let config = Arc::new(server::Config {
            keys: vec![PrivateKey::from(Ed25519Keypair::from_seed(&[2u8; 32]))],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let agent = json!({"terminal_id":format!("kite-harness-{THREAD}"),"pane_id":format!("kite-harness-{THREAD}"),"workspace_id":"owned","tab_id":"owned","agent":provider,"agent_status":"blocked","revision":1,"interactive_ready":true,"agent_session":{"source":"kite:harness","agent":provider,"kind":"id","value":THREAD}});
        let seen = Arc::new(Mutex::new(vec![]));
        let exec_commands = Arc::new(Mutex::new(vec![]));
        let shared_exec_commands = exec_commands.clone();
        let on_turn: OnTurn = Arc::new(Mutex::new(None));
        let on_turn_request = on_turn.clone();
        let providers_list = Arc::new(Mutex::new(Vec::<providers::Provider>::new()));
        let shared_providers = providers_list.clone();
        let catalog = Arc::new(Mutex::new(json!({"revision":1,"now_ms":1,"sessions":[]})));
        let shared_catalog = catalog.clone();
        let deletion_reply = Arc::new(Mutex::new(DeletionReply::default()));
        let shared_deletion_reply = deletion_reply.clone();
        let opened = Arc::new(Mutex::new(Value::Null));
        let shared_opened = opened.clone();
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let records = seen.clone();
        let native_agent = agent.clone();
        let listener = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let handler = Peer {
                    agent: native_agent.clone(),
                    providers: shared_providers.clone(),
                    catalog: shared_catalog.clone(),
                    deletion_reply: shared_deletion_reply.clone(),
                    opened: shared_opened.clone(),
                    seen: records.clone(),
                    exec_commands: shared_exec_commands.clone(),
                    on_turn: on_turn_request.clone(),
                    permission: permission.clone(),
                    channels: BTreeMap::new(),
                    active: permission.is_none(),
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
            Arc::new(Secrets::default()),
            Arc::new(ObserverSink),
            AuthRegistry::loopback_for_test(),
        );
        let directory = tempfile::tempdir().unwrap();
        *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
        let connection = Arc::new(Connected {
            machine: None,
            generation: 0,
            host: Host {
                id: "owned-host".into(),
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
            provider_scan: Mutex::new(ProviderScanState::default()),
        });
        core.chat_clients
            .lock()
            .await
            .insert(AgentKey::new(&connection.host.id, &agent), client.clone());
        *lock(&core.connected) = Some(connection.clone());
        core.select(
            Some(ConversationKey::new("owned-host", &agent.terminal_id)),
            |state| {
                state.selected_host = Some("owned-host".into());
                state.agents = vec![agent.clone()];
            },
        );
        core.update_live(
            &ConversationKey::new("owned-host", &agent.terminal_id),
            |live| {
                live.approval = client.runtime().approval();
                live.composer.selection = client.initial.clone();
            },
        );
        Self {
            core,
            client,
            agent,
            providers: providers_list,
            catalog,
            deletion_reply,
            opened,
            connection,
            seen,
            exec_commands,
            on_turn,
            ssh,
            listener,
            _directory: directory,
        }
    }
    pub(super) async fn stop(self) {
        self.ssh.close().await.unwrap();
        self.listener.abort();
    }
}

#[tokio::test]
async fn a_send_receipt_follows_catalog_registration_during_the_native_request() {
    let fixture = Fixture::start("ply").await;
    let core = &fixture.core;
    core.update(|snapshot| {
        snapshot.providers = vec![providers::Provider {
            id: "ply".into(),
            managed_chat: true,
            models: true,
            attachments: true,
            skills: false,
            usage: false,
            pause: false,
            terminal: false,
            release: false,
        }]
    });
    let mut record = kite_agent::sessions::Record::draft(
        "registered".into(),
        "ply".into(),
        "owned".into(),
        None,
        1,
    );
    record.reference = fixture.agent.agent_session.clone();
    record.terminal_id = fixture.agent.terminal_id.clone();
    let catalog = kite_agent::sessions::Catalog {
        revision: 2,
        now_ms: 1,
        sessions: vec![record],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
    let during_send = Arc::downgrade(core);
    *lock(&fixture.on_turn) = Some(Box::new(move || {
        let core = during_send.upgrade().unwrap();
        core.install_catalog("owned-host", &catalog).unwrap();
        core.update(|_| {});
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some("registered")
        );
    }));
    let defaults = StandaloneDefaults {
        provider: Some("codex".into()),
        model: Some("chosen".into()),
        policy: Some("strict".into()),
        ..Default::default()
    };
    core.standalone_defaults(Some(defaults.clone())).unwrap();
    core.prompt_agent(
        fixture.agent.terminal_id.clone(),
        "owned in-flight prompt".into(),
    )
    .await
    .unwrap();
    let turn = lock(&fixture.seen)
        .iter()
        .find(|r| r["method"] == "turn/start")
        .cloned()
        .unwrap();
    assert_eq!(turn["params"]["_kiteStandalone"], json!(defaults));
    assert_eq!(turn["params"]["input"][0]["text"], "owned in-flight prompt");
    let snapshot = core.snapshot();
    assert_eq!(snapshot.conversation_context(), "owned-host/registered");
    assert_eq!(snapshot.conversation.len(), 1);
    assert_eq!(snapshot.conversation[0].text(), "owned in-flight prompt");
    assert!(snapshot.failure.is_none(), "{:?}", snapshot.failure);
    assert!(
        core.read_live(
            &ConversationKey::new("owned-host", &fixture.agent.terminal_id),
            |_| ()
        )
        .is_none()
    );
    assert_eq!(
        lock(&fixture.seen)
            .iter()
            .filter(|request| request["method"] == "turn/start")
            .count(),
        1
    );
    fixture.stop().await;
}

#[tokio::test]
async fn failed_terminal_reads_still_publish_rpc_approvals_and_completed_turns() {
    let f = Fixture::start("codex").await;
    let id = &f.agent.terminal_id;
    let key = ConversationKey::new("owned-host", id);
    f.core.update_live(&key, |live| {
        live.agent_output = "last screen".into();
        live.response_activity = ResponseActivity::Thinking;
        live.approval = None;
    });
    f.core
        .update(|state| state.agents[0].agent_status = "blocked".into());
    f.core.refresh_agent(&f.connection, &key, id, 0).await;
    let waiting = f.core.snapshot();
    assert_eq!(waiting.response_activity, ResponseActivity::Waiting);
    assert!(waiting.approval.is_some());
    f.core
        .update(|state| state.agents[0].agent_status = "working".into());
    f.client
        .request("fixture/resolved", json!({}))
        .await
        .unwrap();
    f.core.refresh_agent(&f.connection, &key, id, 0).await;
    assert_eq!(
        f.core.snapshot().response_activity,
        ResponseActivity::Thinking
    );
    assert!(f.core.snapshot().approval.is_none());
    f.client
        .request("fixture/complete", json!({}))
        .await
        .unwrap();
    assert_eq!(f.client.runtime().phase(), ResponseActivity::Idle);
    f.core.refresh_agent(&f.connection, &key, id, 0).await;
    let done = f.core.snapshot();
    assert_eq!(done.response_activity, ResponseActivity::Idle);
    assert!(done.approval.is_none());
    assert_eq!(done.agent_output, "last screen");
    // The fallback read failed while blocked. During the active chat and
    // afterwards the terminal is hidden, so no further screen read is sent.
    assert_eq!(
        lock(&f.seen)
            .iter()
            .filter(|r| r["method"] == "agent.read")
            .count(),
        1
    );
    let error = f
        .core
        .refresh_terminal_output(id.clone())
        .await
        .unwrap_err();
    assert!(error.to_string().contains("screen read failed"));
    assert_eq!(
        lock(&f.seen)
            .iter()
            .filter(|r| r["method"] == "agent.read")
            .count(),
        2
    );
    assert!(lock(&f.seen).iter().all(|r| r["method"] != "turn/start"));
    f.stop().await;
}

#[tokio::test]
async fn interruption_reaches_each_managed_owner_and_rejects_stale_or_paused_controls() {
    for provider in ["codex", "dsh", "ply", "antigravity", "pi"] {
        let fixture = Fixture::start(provider).await;
        let id = fixture.agent.terminal_id.clone();
        let key = ConversationKey::new("owned-host", &id);
        fixture.core.update_live(&key, |live| {
            live.composer.ready = true;
        });
        fixture.core.update(|s| {
            s.providers = vec![providers::Provider {
                id: provider.into(),
                managed_chat: true,
                models: true,
                attachments: true,
                skills: false,
                usage: false,
                pause: false,
                terminal: false,
                release: true,
            }];
        });
        assert!(
            fixture
                .core
                .interrupt_agent("stale-agent".into())
                .await
                .is_err()
        );
        fixture.core.update_live(&key, |live| {
            live.agent_pause = AgentPause::Paused;
        });
        assert!(fixture.core.interrupt_agent(id.clone()).await.is_err());
        fixture.core.update_live(&key, |live| {
            live.agent_pause = AgentPause::Running;
        });
        fixture.core.interrupt_agent(id.clone()).await.unwrap();
        assert_eq!(fixture.client.runtime().phase(), ResponseActivity::Idle);
        assert!(fixture.client.runtime().approval().is_none());
        // Tapping a now-stale stop action must not send another cancellation or a new turn.
        fixture.core.interrupt_agent(id).await.unwrap();
        let seen = lock(&fixture.seen).clone();
        assert_eq!(
            seen.iter()
                .filter(|r| r["method"] == "turn/interrupt")
                .count(),
            1
        );
        assert!(seen.iter().all(|r| r["method"] != "turn/start"));
        fixture.stop().await;
    }
}

#[tokio::test]
async fn approval_reaches_managed_owner_when_herdr_has_no_agent() {
    for provider in ["ply", "dsh", "codex", "antigravity", "pi"] {
        for choice in [0, 1] {
            let fixture = Fixture::start(provider).await;
            let request = fixture.client.runtime().approval().unwrap().id;
            assert!(
                fixture
                    .core
                    .respond_approval(
                        fixture.agent.terminal_id.clone(),
                        "rpc-stale".into(),
                        choice
                    )
                    .await
                    .is_err()
            );
            fixture
                .core
                .respond_approval(fixture.agent.terminal_id.clone(), request.clone(), choice)
                .await
                .unwrap();
            fixture
                .client
                .request("config/read", json!({}))
                .await
                .unwrap(); // ordered barrier after the response
            let replies: Vec<_> = lock(&fixture.seen)
                .iter()
                .filter(|request| request.get("method").is_none())
                .cloned()
                .collect();
            assert_eq!(replies.len(), 1);
            assert_eq!(replies[0]["id"], "permission-1");
            assert_eq!(
                replies[0]["result"]["decision"],
                if choice == 0 { "accept" } else { "decline" }
            );
            assert!(
                fixture
                    .core
                    .respond_approval(fixture.agent.terminal_id.clone(), request, choice)
                    .await
                    .is_err()
            );
            fixture.stop().await;
        }
    }
}

#[tokio::test]
async fn permission_choice_survives_model_changes_and_reaches_next_native_turn() {
    let fixture = Fixture::start("ply").await;
    let id = fixture.agent.terminal_id.clone();
    assert!(
        fixture
            .core
            .set_chat_setting(id.clone(), "approval_mode".into(), "invented".into())
            .await
            .is_err()
    );
    fixture
        .core
        .set_chat_setting(id.clone(), "approval_mode".into(), "risk".into())
        .await
        .unwrap();
    fixture
        .core
        .set_chat_model(id, "fixture".into(), "high".into())
        .await
        .unwrap();
    assert!(
        lock(&fixture.seen)
            .iter()
            .all(|request| request["method"] != "turn/start")
    );
    let selection = fixture.core.snapshot().composer.selection;
    assert_eq!(selection.settings["approval_mode"], "risk");
    fixture
        .client
        .send(&[Block::Text("owned test".into())], &selection, &[])
        .await
        .unwrap();
    let requests = lock(&fixture.seen).clone();
    let turn = requests
        .iter()
        .find(|request| request["method"] == "turn/start")
        .unwrap();
    assert!(turn["params"].get("_kiteStandalone").is_none());
    assert_eq!(turn["params"]["sessionSettings"]["approval_mode"], "risk");
    let stored: BTreeMap<String, Selection> = lock(&fixture.core.store)
        .as_ref()
        .unwrap()
        .read_document("chat-settings")
        .unwrap()
        .unwrap();
    assert_eq!(
        stored.values().next().unwrap().settings["approval_mode"],
        "risk"
    );
    fixture.stop().await;
}

fn enable_codex_models(core: &AppCore) {
    core.update(|snapshot| {
        snapshot.providers = vec![providers::Provider {
            id: "codex".into(),
            managed_chat: true,
            models: true,
            attachments: false,
            skills: false,
            usage: false,
            pause: false,
            terminal: false,
            release: false,
        }];
    });
}

#[tokio::test]
async fn opening_a_confirmed_thread_connects_the_composer_without_an_inventory_poll() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    enable_codex_models(core);
    let mut record = kite_agent::sessions::Record::draft(
        "saved".into(),
        "codex".into(),
        "Saved".into(),
        None,
        1,
    );
    record.reference = fixture.agent.agent_session.clone();
    let reference = record.reference.as_mut().unwrap();
    reference.value = NEW_THREAD.into();
    reference.source = "kite:codex".into();
    *lock(&fixture.opened) = json!({
        "terminal_id":"hc:t42","pane_id":"hc:t42","workspace_id":"hc","tab_id":"hc:t42",
        "agent":"codex","revision":1,"agent_status":"idle","interactive_ready":true,
        "agent_session":reference
    });
    record.archived = true;
    *lock(&fixture.catalog) = json!({"revision":1,"now_ms":1,"sessions":[record]});
    lock(&fixture.seen).clear();
    core.resume_session("saved".into()).await.unwrap();
    // This fixture has no background poller. The command must start the real handshake.
    tokio::time::timeout(Duration::from_secs(3), async {
        while !core.snapshot().composer.ready {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let current = core.snapshot();
    assert_eq!(current.selected_agent.as_deref(), Some("hc:t42"));
    assert_eq!(current.selected_session.as_deref(), Some("saved"));
    assert!(
        current
            .agents
            .iter()
            .any(|a| a.terminal_id == fixture.agent.terminal_id)
    );
    assert!(
        current
            .sessions
            .iter()
            .any(|r| r.id == "saved" && !r.archived && r.agent_id == current.selected_agent)
    );
    assert!(current.approval.is_none());
    let seen = lock(&fixture.seen).clone();
    assert!(!seen.iter().any(|r| r["method"] == "agent.list"));
    assert!(
        seen.iter()
            .any(|r| r["method"] == "thread/resume" && r["params"]["threadId"] == NEW_THREAD)
    );
    fixture.stop().await;
}

#[tokio::test]
async fn activation_rejects_a_different_thread_before_opening_its_chat_channel() {
    let fixture = Fixture::start("codex").await;
    let mut record = kite_agent::sessions::Record::draft(
        "saved".into(),
        "codex".into(),
        "Saved".into(),
        None,
        1,
    );
    record.reference = fixture.agent.agent_session.clone();
    record.reference.as_mut().unwrap().value = NEW_THREAD.into();
    *lock(&fixture.catalog) = json!({"revision":1,"now_ms":1,"sessions":[record]});
    *lock(&fixture.opened) = json!({
        "terminal_id":"hc:t42","pane_id":"hc:t42","workspace_id":"hc","tab_id":"hc:t42",
        "agent":"codex","revision":1,"agent_status":"idle","interactive_ready":true,
        "agent_session":fixture.agent.agent_session
    });
    lock(&fixture.seen).clear();
    let err = fixture
        .core
        .resume_session("saved".into())
        .await
        .unwrap_err();
    assert!(err.to_string().contains("session thread changed"));
    assert!(lock(&fixture.seen).is_empty());
    fixture.stop().await;
}

#[tokio::test]
async fn standalone_open_uses_resolved_model_until_local_choice() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    let id = fixture.agent.terminal_id.clone();
    let conversation = ConversationKey::new("owned-host", &id);
    let mut row =
        kite_agent::sessions::Record::draft(id.clone(), "codex".into(), String::new(), None, 1);
    row.reference = fixture.agent.agent_session.clone();
    row.delegation = Some(
        serde_json::from_value(json!({
            "spawnedBy":{"machine":"sender","sessionId":"origin"},
            "policy":"human_in_the_loop"
        }))
        .unwrap(),
    );
    let mut wire = serde_json::to_value(&row).unwrap();
    wire["acp_selection"] = json!({"model":"fast-only","effort":"max","serviceTier":"priority"});
    lock(&core.session_book).catalogs.insert(
        "owned-host".into(),
        vec![serde_json::from_value(wire).unwrap()],
    );
    let read = || {
        core.chat_selection(
            &conversation,
            &AgentKey::new("owned-host", &fixture.agent),
            &fixture.client,
        )
        .unwrap()
    };
    let selected = read();
    assert_eq!(selected.model, "fast-only");
    assert_eq!(selected.effort, "max");
    assert_eq!(selected.service_tier.as_deref(), Some("priority"));
    core.set_chat_setting(id.clone(), "approval_mode".into(), "risk".into())
        .await
        .unwrap();
    assert_eq!(read().model, "fast-only");
    core.set_chat_model(id, "standard-only".into(), "high".into())
        .await
        .unwrap();
    let local = read();
    assert_eq!(local.model, "standard-only");
    assert_eq!(local.settings["approval_mode"], "risk");
    fixture.stop().await;
}

#[tokio::test]
async fn standalone_reopen_displays_owner_permissions_and_only_sends_explicit_edits() {
    for (provider, setting, initial, takeover, local, choices) in [
        (
            "codex",
            "approval_policy",
            "on-request",
            "never",
            "untrusted",
            &["on-request", "never", "untrusted"][..],
        ),
        (
            "antigravity",
            "tool_permission",
            "default",
            "turbo",
            "default",
            &["default", "turbo"],
        ),
        (
            "pi",
            "tool_permission",
            "turbo",
            "turbo",
            "default",
            &["default", "turbo"],
        ),
        (
            "ply",
            "approval_mode",
            "ask",
            "bypass",
            "risk",
            &["ask", "risk", "bypass"],
        ),
        (
            "ply",
            "approval_mode",
            "ask",
            "auto",
            "risk",
            &["ask", "risk", "auto"],
        ),
        (
            "dsh",
            "permissions",
            "ask",
            "allow",
            "ask",
            &["ask", "allow"],
        ),
    ] {
        let permission = Arc::new(Mutex::new(FixturePermission {
            id: setting,
            current: initial.into(),
            choices,
        }));
        let fixture = Fixture::start_with_permission(provider, Some(permission.clone())).await;
        let core = &fixture.core;
        let id = fixture.agent.terminal_id.clone();
        let conversation = ConversationKey::new("owned-host", &id);
        let key = AgentKey::new(&conversation.host, &fixture.agent);
        core.update(|snapshot| {
            snapshot.providers = vec![providers::Provider {
                id: provider.into(),
                managed_chat: true,
                models: true,
                attachments: false,
                skills: false,
                usage: false,
                pause: false,
                terminal: false,
                release: false,
            }];
        });
        let is_codex = provider == "codex";
        let (model, effort) = if is_codex {
            ("fast-only", "max")
        } else {
            ("fixture", "high")
        };
        let mut row = kite_agent::sessions::Record::draft(
            id.clone(),
            provider.into(),
            String::new(),
            None,
            1,
        );
        row.reference = fixture.agent.agent_session.clone();
        row.terminal_id = id.clone();
        row.acp_selection =
            Some(serde_json::from_value(json!({"model":model,"effort":effort})).unwrap());
        let mut install = |policy, revision| {
            row.delegation = Some(
                serde_json::from_value(json!({
                    "spawnedBy":{"machine":"sender","sessionId":"origin"},"policy":policy,
                }))
                .unwrap(),
            );
            let catalog = kite_agent::sessions::Catalog {
                revision,
                now_ms: 1,
                sessions: vec![row.clone()],
            };
            *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
            core.install_catalog(&conversation.host, &catalog).unwrap();
        };
        let refresh =
            || core.refresh_composer(&fixture.connection, &conversation, &fixture.agent, 0);
        let displayed = || {
            let composer = core.snapshot().composer;
            assert!(composer.ready, "{provider}");
            assert_eq!(composer.selection.model, model, "{provider}");
            assert_eq!(composer.selection.effort, effort, "{provider}");
            composer
                .settings
                .into_iter()
                .find(|entry| entry.id == setting)
                .unwrap()
                .current_value
        };

        install("strict", 2);
        refresh().await;
        assert_eq!(displayed(), initial, "{provider} initial open");
        assert_eq!(
            core.session_record(&conversation.host, &id)
                .unwrap()
                .delegation
                .unwrap()
                .policy,
            DelegationPolicy::Strict
        );
        assert!(core.snapshot().composer.selection.settings.is_empty());

        let other = ChatClient::connect(&fixture.ssh, &fixture.agent.pane_id, THREAD)
            .await
            .unwrap();
        let mut explicit = other.initial.clone();
        explicit.settings.insert(setting.into(), takeover.into());
        other
            .send(&[Block::Text("Take over".into())], &explicit, &[])
            .await
            .unwrap();
        install("human_in_the_loop", 3);
        refresh().await;
        assert_eq!(displayed(), takeover, "{provider} reused connection");
        assert!(core.chat_clients.lock().await.remove(&key).is_some());
        refresh().await;
        assert_eq!(displayed(), takeover, "{provider} fresh connection");
        assert!(core.snapshot().composer.selection.settings.is_empty());

        let sent_turn = || {
            lock(&fixture.seen)
                .iter()
                .rev()
                .find(|r| r["method"] == "turn/start")
                .unwrap()["params"]
                .clone()
        };
        lock(&fixture.seen).clear();
        core.prompt_agent(id.clone(), "Continue".into())
            .await
            .unwrap();
        let params = sent_turn();
        assert_eq!(params["model"], model, "{provider}");
        assert!(params.get("sessionSettings").is_none(), "{provider}");
        assert!(params.get("approvalPolicy").is_none(), "{provider}");
        assert_eq!(lock(&permission).current, takeover, "{provider}");
        let saved: BTreeMap<AgentKey, Selection> = lock(&core.store)
            .as_ref()
            .unwrap()
            .read_document("chat-settings")
            .unwrap()
            .unwrap_or_default();
        assert!(
            saved
                .values()
                .all(|selection| selection.settings.is_empty())
        );

        core.set_chat_setting(id.clone(), setting.into(), local.into())
            .await
            .unwrap();
        refresh().await;
        assert_eq!(displayed(), local, "{provider} local edit");
        assert_eq!(lock(&permission).current, takeover, "{provider}");
        core.prompt_agent(id.clone(), "Use my permission choice".into())
            .await
            .unwrap();
        let params = sent_turn();
        if is_codex {
            assert_eq!(params["approvalPolicy"], local);
        } else {
            assert_eq!(params["sessionSettings"], json!({(setting):local}));
        }
        assert_eq!(lock(&permission).current, local, "{provider}");
        if is_codex {
            for (choice, expected) in [("never", "never"), ("default", "on-request")] {
                core.set_chat_setting(id.clone(), setting.into(), choice.into())
                    .await
                    .unwrap();
                lock(&fixture.seen).clear();
                core.prompt_agent(id.clone(), "Check host policy".into())
                    .await
                    .unwrap();
                assert_eq!(sent_turn()["approvalPolicy"], expected);
                assert_eq!(lock(&permission).current, expected);
                assert_eq!(
                    lock(&fixture.seen)
                        .iter()
                        .any(|r| r["method"] == "config/read"),
                    choice == "default"
                );
            }
        }
        fixture.stop().await;
    }
}

#[tokio::test]
async fn new_session_restores_only_the_last_model_and_effort_before_the_first_turn() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    enable_codex_models(core);
    let id = fixture.agent.terminal_id.clone();
    core.set_chat_setting(id.clone(), "approval_mode".into(), "bypass".into())
        .await
        .unwrap();
    core.set_chat_setting(
        id.clone(),
        composer::SPEED_SETTING.into(),
        "priority".into(),
    )
    .await
    .unwrap();
    core.set_chat_model(id.clone(), "fast-only".into(), "max".into())
        .await
        .unwrap();
    assert!(
        core.set_chat_model(id.clone(), "fixture".into(), "unsupported".into())
            .await
            .is_err()
    );

    // Reopen the store, then create a session whose owner starts asynchronously.
    *lock(&core.store) = Some(Store::open(fixture._directory.path()).unwrap());
    *lock(&fixture.opened) = json!({"terminal_id":"new","pane_id":"new-pane","workspace_id":"owned",
        "tab_id":"owned","agent":"codex","agent_status":"working","revision":1,"launch_pending":true});
    core.create_session("codex".into(), String::new(), "New".into())
        .await
        .unwrap();
    let session = core.snapshot().selected_session.unwrap();
    core.set_chat_model(id, "standard-only".into(), "high".into())
        .await
        .unwrap();
    let mut agent = fixture.agent.clone();
    agent.terminal_id = "new".into();
    agent.pane_id = "new-pane".into();
    agent.agent_session.as_mut().unwrap().value = NEW_THREAD.into();
    let mut catalog: kite_agent::sessions::Catalog =
        serde_json::from_value(lock(&fixture.catalog).clone()).unwrap();
    catalog.revision += 1;
    let row = catalog
        .sessions
        .iter_mut()
        .find(|r| r.id == session)
        .unwrap();
    row.terminal_id = agent.terminal_id.clone();
    row.reference = agent.agent_session.clone();
    *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
    core.install_catalog("owned-host", &catalog).unwrap();
    let conversation = ConversationKey::new("owned-host", session);
    // The fixture's discovery scan is empty until the new owner reports ready.
    enable_codex_models(core);
    core.select(Some(conversation.clone()), |s| {
        s.agents = vec![agent.clone()]
    });
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;
    let choice = core.snapshot().composer.selection;
    assert_eq!(choice.model, "fast-only");
    assert_eq!(choice.effort, "max");
    assert!(choice.settings.is_empty());
    assert!(choice.service_tier.is_none());

    core.prompt_agent(agent.terminal_id, "First turn".into())
        .await
        .unwrap();
    let requests = lock(&fixture.seen).clone();
    let turn = requests
        .iter()
        .find(|r| r["method"] == "turn/start")
        .unwrap();
    assert_eq!(turn["params"]["threadId"], NEW_THREAD);
    assert_eq!(turn["params"]["model"], "fast-only");
    assert_eq!(turn["params"]["effort"], "max");
    assert!(turn["params"].get("serviceTier").is_none());
    fixture.stop().await;
}

#[tokio::test]
async fn legacy_model_choices_stay_scoped_and_follow_the_live_catalog() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    let host = "owned-host";
    let original = AgentKey::new(host, &fixture.agent);
    let legacy = Selection {
        model: "fast-only".into(),
        effort: "unavailable".into(),
        settings: BTreeMap::from([("approval_mode".into(), "bypass".into())]),
        service_tier: Some("priority".into()),
    };
    lock(&core.store)
        .as_ref()
        .unwrap()
        .write_document(
            "chat-settings",
            &BTreeMap::from([(original.clone(), legacy.clone())]),
        )
        .unwrap();
    let open = |host: &str, provider: &str, session: &str| {
        core.inherit_session_model(host, provider, session).unwrap();
        core.chat_selection(
            &ConversationKey::new(host, session),
            &AgentKey::for_source(host, session),
            &fixture.client,
        )
        .unwrap()
    };
    let inherited = open(host, "codex", "new");
    assert_eq!(inherited.model, "fast-only");
    assert_eq!(inherited.effort, "high");
    assert!(inherited.settings.is_empty() && inherited.service_tier.is_none());
    assert_eq!(open(host, "ply", "other-provider"), fixture.client.initial);
    assert_eq!(
        open("another-host", "codex", "other-host"),
        fixture.client.initial
    );

    let mut settings: BTreeMap<AgentKey, Selection> = lock(&core.store)
        .as_ref()
        .unwrap()
        .read_document("chat-settings")
        .unwrap()
        .unwrap();
    assert_eq!(settings[&original], legacy);
    settings.insert(
        AgentKey::last_model(host, "codex"),
        Selection {
            model: "retired".into(),
            ..Selection::default()
        },
    );
    lock(&core.store)
        .as_ref()
        .unwrap()
        .write_document("chat-settings", &settings)
        .unwrap();
    assert_eq!(open(host, "codex", "retired-model"), fixture.client.initial);
    fixture.stop().await;
}

#[tokio::test]
async fn codex_speed_uses_advertised_tiers_and_applies_to_the_next_message() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    let id = fixture.agent.terminal_id.clone();
    enable_codex_models(core);
    core.update_live(&ConversationKey::new("owned-host", &id), |live| {
        live.composer.ready = true;
        live.composer.settings = fixture.client.displayed_settings(&fixture.client.initial);
    });
    let setting = || {
        core.snapshot()
            .composer
            .settings
            .into_iter()
            .find(|setting| setting.id == composer::SPEED_SETTING)
    };
    let select_speed =
        |tier: &str| core.set_chat_setting(id.clone(), composer::SPEED_SETTING.into(), tier.into());
    let options = |setting: composer::SessionSetting| {
        setting
            .options
            .into_iter()
            .map(|option| option.value)
            .collect::<Vec<_>>()
    };
    assert_eq!(setting().unwrap().current_value, "default");
    assert_eq!(
        options(setting().unwrap()),
        ["default", "priority", "ultrafast"]
    );
    assert!(select_speed("invented").await.is_err());
    select_speed("priority").await.unwrap();
    core.set_chat_model(id.clone(), "fast-only".into(), "high".into())
        .await
        .unwrap();
    assert_eq!(setting().unwrap().current_value, "priority");
    assert_eq!(options(setting().unwrap()), ["default", "priority"]);
    assert!(select_speed("ultrafast").await.is_err());
    assert!(
        lock(&fixture.seen)
            .iter()
            .all(|r| r["method"] != "turn/start")
    );
    core.prompt_agent(id.clone(), "Owned fast prompt".into())
        .await
        .unwrap();

    core.set_chat_model(id.clone(), "fixture".into(), "high".into())
        .await
        .unwrap();
    select_speed("ultrafast").await.unwrap();
    core.prompt_agent(id.clone(), "Owned ultrafast prompt".into())
        .await
        .unwrap();
    core.set_chat_model(id.clone(), "standard-only".into(), "high".into())
        .await
        .unwrap();
    assert!(setting().is_none());
    assert!(select_speed("priority").await.is_err());
    core.prompt_agent(id, "Owned standard prompt".into())
        .await
        .unwrap();

    let requests = lock(&fixture.seen).clone();
    let tiers = requests
        .iter()
        .filter(|request| request["method"] == "turn/start")
        .map(|request| request["params"]["serviceTier"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(tiers, ["priority", "ultrafast", "default"]);
    fixture.stop().await;
}

#[tokio::test]
async fn approval_of_an_unselected_conversation_waits_and_shows_after_switching_back() {
    let fixture = Fixture::start("ply").await;
    let core = &fixture.core;
    let request = fixture.client.runtime().approval().unwrap().id;
    core.update_live(
        &ConversationKey::new("owned-host", &fixture.agent.terminal_id),
        |live| live.approval = None,
    );
    let waiting = ConversationKey::new("owned-host", "waiting");
    let other = ConversationKey::new("owned-host", "other");
    let mut bound =
        kite_agent::sessions::Record::draft("waiting".into(), "ply".into(), String::new(), None, 1);
    bound.reference = fixture.agent.agent_session.clone();
    let idle =
        kite_agent::sessions::Record::draft("other".into(), "ply".into(), String::new(), None, 1);
    let catalog = kite_agent::sessions::Catalog {
        revision: 1,
        now_ms: 1,
        sessions: vec![bound.clone(), idle.clone()],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
    core.install_catalog("owned-host", &catalog).unwrap();
    core.select(Some(other.clone()), |s| {
        s.sessions = sessions::views(&catalog.sessions, &s.agents, s.session_sort);
    });
    // Registration already adopted the pane runtime; the background RPC is still unread.
    assert_eq!(
        core.read_live(&waiting, |live| live.approval.is_none()),
        Some(true)
    );
    assert!(core.snapshot().approval.is_none());

    // The request arrives while another conversation is on screen.
    core.refresh_session_activity(&fixture.connection, 0).await;
    let on_screen = core.snapshot();
    assert_eq!(on_screen.conversation_context(), "owned-host/other");
    assert!(on_screen.approval.is_none());
    assert_eq!(
        core.read_live(&waiting, |live| live
            .approval
            .as_ref()
            .map(|a| a.id.clone())),
        Some(Some(request.clone()))
    );

    // An identical poll must not wake every native observer again.
    core.refresh_session_activity(&fixture.connection, 0).await;
    assert_eq!(core.snapshot().revision, on_screen.revision);

    // Switching back shows it at once, before any refresh reads it again.
    core.select(Some(waiting.clone()), |_| {});
    let back = core.snapshot();
    assert_eq!(back.conversation_context(), "owned-host/waiting");
    assert_eq!(
        back.selected_agent.as_ref(),
        Some(&fixture.agent.terminal_id)
    );
    assert_eq!(back.approval.as_ref().unwrap().id, request);

    // A real open keeps it, and it is answered through the owning conversation.
    core.select(Some(other.clone()), |_| {});
    assert!(core.snapshot().approval.is_none());
    core.open_session("waiting".into()).await.unwrap();
    assert_eq!(core.snapshot().approval.as_ref().unwrap().id, request);
    core.respond_approval(fixture.agent.terminal_id.clone(), request, 0)
        .await
        .unwrap();
    assert!(core.snapshot().approval.is_none());
    fixture.stop().await;
}

#[tokio::test]
async fn a_notice_routes_a_waiting_request_to_its_own_conversation() {
    let fixture = Fixture::start("dsh").await;
    let core = &fixture.core;
    let request = fixture.client.runtime().approval().unwrap().id;
    core.update_live(
        &ConversationKey::new("owned-host", &fixture.agent.terminal_id),
        |live| live.approval = None,
    );
    let waiting = ConversationKey::new("owned-host", "waiting");
    let mut bound =
        kite_agent::sessions::Record::draft("waiting".into(), "dsh".into(), String::new(), None, 1);
    bound.reference = fixture.agent.agent_session.clone();
    core.install_catalog(
        "owned-host",
        &kite_agent::sessions::Catalog {
            revision: 1,
            now_ms: 1,
            sessions: vec![bound],
        },
    )
    .unwrap();
    core.select(
        Some(ConversationKey::new("owned-host", "elsewhere")),
        |_| {},
    );
    core.route_notice(&fixture.connection, &waiting).await;
    assert!(core.snapshot().approval.is_none());
    assert_eq!(
        core.read_live(&waiting, |live| live
            .approval
            .as_ref()
            .map(|a| a.id.clone())),
        Some(Some(request))
    );
    // A notice about an unknown conversation changes nothing.
    core.route_notice(
        &fixture.connection,
        &ConversationKey::new("owned-host", "gone"),
    )
    .await;
    assert!(
        core.read_live(&ConversationKey::new("owned-host", "gone"), |_| ())
            .is_none()
    );
    fixture.stop().await;
}

#[tokio::test]
async fn a_startup_failure_reports_its_cause_only_in_the_selected_conversation() {
    let fixture = Fixture::start("ply").await;
    let core = &fixture.core;
    let key = ConversationKey::new("owned-host", "failed-start");
    let details = "Provider connection timed out during session initialization";
    *lock(&fixture.opened) = json!({ "startup_error": details });
    core.select(Some(key), |_| {});
    assert!(
        core.activate_session(&fixture.connection, "failed-start")
            .await
            .is_err()
    );
    let failed = core.snapshot().failure.unwrap();
    assert_eq!(failed.code, FailureCode::AgentStart);
    assert!(failed.details.contains(details));
    core.select(Some(ConversationKey::new("owned-host", "other")), |_| {});
    assert!(core.snapshot().failure.is_none());
    fixture.stop().await;
}

#[tokio::test]
async fn shared_client_deletion_requires_confirmation_and_syncs_to_another_connected_client() {
    use kite_agent::sessions::{Catalog, Record};

    // Both hosts expose drafts and have no visible live agents.
    let fixture = Fixture::start("unlisted").await;
    let other = Fixture::start("unlisted").await;
    let host = fixture.connection.host.clone();
    let other_host = Host {
        id: "other-host".into(),
        ..other.connection.host.clone()
    };
    let target = Record::draft("a".repeat(32), "ply".into(), "Target".into(), None, 2);
    let retained = Record::draft(
        format!("{}b", "a".repeat(31)),
        "ply".into(),
        "Retained".into(),
        None,
        1,
    );
    let before = Catalog {
        revision: 1,
        now_ms: 2,
        sessions: vec![target.clone(), retained.clone()],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&before).unwrap();
    *lock(&other.catalog) = serde_json::to_value(Catalog {
        sessions: vec![target.clone()],
        ..before
    })
    .unwrap();

    let directory = tempfile::tempdir().unwrap();
    let mirror_directory = tempfile::tempdir().unwrap();
    let client = ClientCore::with_auth(
        Arc::new(Secrets::default()),
        Arc::new(ObserverSink),
        AuthRegistry::loopback_for_test(),
    );
    let mirror = ClientCore::with_auth(
        Arc::new(Secrets::default()),
        Arc::new(ObserverSink),
        AuthRegistry::loopback_for_test(),
    );
    let doc = ConversationKey::new(&host.id, &target.id).cache_document();
    let store = Store::open(directory.path()).unwrap();
    let mirror_store = Store::open(mirror_directory.path()).unwrap();
    for (core, path, store) in [
        (&client, directory.path(), &store),
        (&mirror, mirror_directory.path(), &mirror_store),
    ] {
        store
            .write_document(&doc, &json!({"messages":[],"available":true,"viewed_ms":1}))
            .unwrap();
        core.initialize(
            path.to_path_buf(),
            "session-deletion-fixture".into(),
            LegacyImport {
                source: "fixture".into(),
                host: Some(host.clone()),
                trusted_keys: vec![],
            },
        )
        .await
        .unwrap();
        core.connect(host.id.clone()).await.unwrap();
        wait_for_catalog(core, &host.id, &[&target.id, &retained.id]).await;
        core.open_session(host.id.clone(), target.id.clone())
            .await
            .unwrap();
    }
    client.save_host(other_host.clone()).await.unwrap();
    client.connect(other_host.id.clone()).await.unwrap();
    wait_for_catalog(&client, &other_host.id, &[&target.id]).await;

    for (reply, detail) in [
        (DeletionReply::OwnerShared, "session owner is shared"),
        (
            DeletionReply::StillPresent,
            "host still lists the requested session",
        ),
    ] {
        *lock(&fixture.deletion_reply) = reply;
        let error = client
            .delete_session(host.id.clone(), target.id.clone())
            .await
            .unwrap_err();
        assert!(
            matches!(error, AppError::Composer(composer::Error::Remote(message)) if message.contains(detail))
        );
        let snapshot = client.snapshot();
        let workspace = snapshot
            .host_connections
            .iter()
            .find(|row| row.host_id == host.id)
            .unwrap();
        assert_eq!(workspace.selected_session.as_ref(), Some(&target.id));
        assert!(
            workspace
                .sessions
                .iter()
                .map(|row| &row.id)
                .eq([&target.id, &retained.id])
        );
        assert_eq!(snapshot.sessions[0].id, target.id);
        assert!(store.read_document::<Value>(&doc).unwrap().is_some());
    }

    *lock(&fixture.deletion_reply) = DeletionReply::Remove;
    client
        .delete_session(host.id.clone(), target.id.clone())
        .await
        .unwrap();
    let snapshot = client.snapshot();
    assert_eq!(snapshot.selected_host.as_ref(), Some(&other_host.id));
    assert_eq!(snapshot.sessions[0].id, target.id);
    let workspace = snapshot
        .host_connections
        .iter()
        .find(|row| row.host_id == host.id)
        .unwrap();
    assert_eq!(workspace.selected_session.as_ref(), Some(&retained.id));
    assert!(
        workspace
            .sessions
            .iter()
            .map(|row| &row.id)
            .eq([&retained.id])
    );
    assert!(store.read_document::<Value>(&doc).unwrap().is_none());

    wait_for_catalog(&mirror, &host.id, &[&retained.id]).await;
    assert_eq!(
        mirror.snapshot().selected_session.as_ref(),
        Some(&retained.id)
    );
    assert!(mirror_store.read_document::<Value>(&doc).unwrap().is_none());
    client
        .delete_session(host.id.clone(), target.id.clone())
        .await
        .unwrap();
    assert_eq!(lock(&fixture.catalog)["revision"], 2);
    assert_eq!(lock(&other.catalog)["sessions"][0]["id"], target.id);

    let later = Record::draft("c".repeat(32), "ply".into(), "Later".into(), None, 3);
    *lock(&fixture.catalog) = serde_json::to_value(Catalog {
        revision: 3,
        now_ms: 3,
        sessions: vec![retained.clone(), later.clone()],
    })
    .unwrap();
    wait_for_catalog(&mirror, &host.id, &[&later.id, &retained.id]).await;
    assert_eq!(
        mirror.snapshot().selected_session.as_ref(),
        Some(&retained.id)
    );

    mirror.disconnect_all().await.unwrap();
    client.disconnect_all().await.unwrap();
    fixture.stop().await;
    other.stop().await;
}

async fn wait_for_catalog(client: &ClientCore, host: &str, ids: &[&str]) {
    tokio::time::timeout(Duration::from_secs(8), async {
        while !client.snapshot().host_connections.iter().any(|workspace| {
            workspace.host_id == host
                && workspace.connection == ConnectionPhase::Connected
                && workspace
                    .sessions
                    .iter()
                    .map(|row| row.id.as_str())
                    .eq(ids.iter().copied())
        }) {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap_or_else(|_| {
        panic!(
            "timed out waiting for {host} session rows {ids:?}: {:?}",
            client.snapshot().host_connections
        )
    });
}

#[tokio::test]
async fn catalog_sync_publishes_remote_removals_during_a_selection_operation() {
    use kite_agent::sessions::{Catalog, Record};

    let fixture = Fixture::start("ply").await;
    let core = &fixture.core;
    let host = &fixture.connection.host.id;
    let sync = || async {
        tokio::time::timeout(
            Duration::from_secs(2),
            core.sync_sessions(&fixture.connection, &[], 0, &mut CatalogCache::default()),
        )
        .await
        .expect("catalog sync waited for the operation lock")
    };
    let retained = Record::draft("retained".into(), "ply".into(), "Retained".into(), None, 1);
    let removed = Record::draft("removed".into(), "ply".into(), "Removed".into(), None, 2);
    let before = Catalog {
        revision: 1,
        now_ms: 1,
        sessions: vec![retained.clone(), removed.clone()],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&before).unwrap();
    sync().await.unwrap();
    core.open_session(retained.id.clone()).await.unwrap();
    let selected = core.selected();
    assert_eq!(core.snapshot().sessions.len(), 2);

    let offline = AppCore::workspace(core, "offline".into(), Arc::new(ObserverSink));
    offline
        .install_catalog(
            "offline",
            &Catalog {
                sessions: vec![removed.clone()],
                ..before.clone()
            },
        )
        .unwrap();
    offline.restore_session_cache();

    let operation = core.operations.lock().await;
    *lock(&fixture.catalog) = json!({"revision":2,"now_ms":2,"sessions":null});
    assert!(sync().await.is_err());
    assert_eq!(core.snapshot().sessions.len(), 2);
    assert!(core.session_record(host, &removed.id).is_some());

    let mut unbound = serde_json::to_value(&retained).unwrap();
    unbound.as_object_mut().unwrap().remove("terminal_id");
    *lock(&fixture.catalog) = json!({"revision":2,"now_ms":2,"sessions":[unbound]});
    sync().await.unwrap();
    assert!(core.session_record(host, &removed.id).is_none());
    assert!(
        core.session_record(host, &retained.id)
            .unwrap()
            .terminal_id
            .is_empty()
    );
    let snapshot = core.snapshot();
    assert_eq!(snapshot.sessions.len(), 1);
    assert_eq!(snapshot.sessions[0].id, retained.id);
    assert_eq!(snapshot.selected_session.as_ref(), Some(&retained.id));
    assert_eq!(core.selected(), selected);
    assert_eq!(offline.snapshot().sessions[0].id, removed.id);

    *lock(&fixture.catalog) = serde_json::to_value(before).unwrap();
    sync().await.unwrap();
    assert_eq!(core.snapshot().sessions.len(), 1);
    assert!(core.session_record(host, &removed.id).is_none());

    *lock(&fixture.catalog) = json!({"revision":3,"now_ms":3,"sessions":[]});
    sync().await.unwrap();
    assert!(core.snapshot().sessions.is_empty());
    assert_eq!(core.selected(), selected);

    core.generation.fetch_add(1, Ordering::SeqCst);
    *lock(&fixture.catalog) = json!({"revision":4,"now_ms":4,"sessions":[removed]});
    sync().await.unwrap();
    assert!(core.snapshot().sessions.is_empty());
    assert!(core.session_record(host, &removed.id).is_none());
    drop(operation);
    fixture.stop().await;
}

#[tokio::test]
async fn a_slow_resume_binds_the_returned_pane_until_it_reports_the_same_thread() {
    let fixture = Fixture::start("ply").await;
    let core = &fixture.core;
    let key = ConversationKey::new("owned-host", "resumed");
    // Another thread than the fixture's own running pane.
    let reference = kite_terminal::api::AgentSession {
        source: "kite:harness".into(),
        agent: "ply".into(),
        kind: "id".into(),
        value: "87654321-4321-4321-4321-cba987654321".into(),
    };
    let mut record =
        kite_agent::sessions::Record::draft("resumed".into(), "ply".into(), String::new(), None, 1);
    record.reference = Some(reference.clone());
    let catalog = kite_agent::sessions::Catalog {
        revision: 1,
        now_ms: 1,
        sessions: vec![record],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
    // The bounded wait in session-open ended before the pane reported its thread.
    let launching = json!({"terminal_id":"slow","pane_id":"slow-pane","workspace_id":"owned","tab_id":"owned","agent":"ply","agent_status":"working","revision":1,"launch_pending":true});
    *lock(&fixture.opened) = launching.clone();
    core.activate_session(&fixture.connection, "resumed")
        .await
        .unwrap();
    let opened = core.snapshot();
    assert_eq!(opened.selected_session.as_deref(), Some("resumed"));
    assert_eq!(opened.selected_agent.as_deref(), Some("slow"));

    // The catalog sync that follows does not undo it, and its history is not a failure.
    let mut pane: Agent = serde_json::from_value(launching).unwrap();
    core.sync_sessions(
        &fixture.connection,
        std::slice::from_ref(&pane),
        0,
        &mut CatalogCache::default(),
    )
    .await
    .unwrap();
    assert_eq!(core.snapshot().selected_agent.as_deref(), Some("slow"));
    core.refresh_selected(&fixture.connection, 0, false)
        .await
        .unwrap();
    let starting = core.snapshot();
    assert_eq!(starting.selected_agent.as_deref(), Some("slow"));
    assert!(
        (starting.history_status.loading || starting.history_status.waiting)
            && !starting.history_status.failed
    );

    core.update_live(&key, |live| {
        live.response_activity = ResponseActivity::Sending;
        live.agent_output = "starting up".into();
    });
    pane.launch_pending = false;
    pane.agent_session = Some(reference);
    core.update(|s| s.agents = vec![pane]);
    let bound = core.snapshot();
    assert_eq!(bound.selected_agent.as_deref(), Some("slow"));
    assert_eq!(bound.response_activity, ResponseActivity::Sending);
    assert_eq!(bound.agent_output, "starting up");
    fixture.stop().await;
}

#[tokio::test]
async fn realtime_stream_watcher_publishes_deltas_wakes_history_and_recovers_after_disconnect() {
    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    let key = ConversationKey::new("owned-host", &fixture.agent.terminal_id);
    core.update_live(&key, |live| {
        live.publish_conversation(
            vec![Arc::new(Item::new(
                "u-1".into(),
                Role::User,
                vec![Block::Text("hello".into())],
            ))],
            true,
        );
    });
    core.refresh_composer(&fixture.connection, &key, &fixture.agent, 0)
        .await;
    let first_client_id = fixture.client.id();
    assert_eq!(
        core.read_live(&key, |live| live.runtime_client_id),
        Some(Some(first_client_id))
    );

    let wake = core
        .read_live(&key, |live| live.history_wake.clone())
        .unwrap();
    fixture
        .client
        .request("fixture/resolved", json!({}))
        .await
        .unwrap();
    for event in [
        json!({"method":"turn/started","params":{"threadId":THREAD,"turn":{"id":"turn-live"}}}),
        json!({"method":"item/started","params":{"threadId":THREAD,"turnId":"turn-live","item":{"id":"msg-live","type":"agentMessage","phase":"final_answer"}}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":THREAD,"turnId":"turn-live","itemId":"msg-live","delta":"Streaming "}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":THREAD,"turnId":"turn-live","itemId":"msg-live","delta":"live!"}}),
    ] {
        fixture
            .client
            .request("fixture/notify", event)
            .await
            .unwrap();
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot
            .conversation
            .iter()
            .any(|m| m.id == "msg-live" && m.text() == "Streaming live!")
        {
            assert_eq!(snapshot.response_activity, ResponseActivity::Responding);
            break;
        }
        assert!(
            Instant::now() < deadline,
            "streamed delta was not published"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert_eq!(
        core.read_live(&key, |live| live.base_conversation.len()),
        Some(1)
    );

    // item/completed wakes history_wake immediately for disk handoff.
    let notified = wake.notified();
    tokio::pin!(notified);
    fixture
        .client
        .request(
            "fixture/notify",
            json!({"method":"item/completed","params":{"threadId":THREAD,"turnId":"turn-live","item":{"id":"msg-live","type":"agentMessage","phase":"final_answer","text":"Streaming live!"}}}),
        )
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), notified)
        .await
        .expect("item/completed must wake history_wake");

    // Closing the proxy mid-turn clears ephemeral stream and reports failure.
    fixture
        .client
        .request("fixture/close", json!({}))
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot.response_activity == ResponseActivity::Failed
            && snapshot.conversation.len() == 1
        {
            assert!(snapshot.composer.details.contains("chat connection closed"));
            break;
        }
        assert!(Instant::now() < deadline, "disconnect was not observed");
        tokio::time::sleep(Duration::from_millis(15)).await;
    }

    // Reconnecting binds a fresh ChatClient and resumes realtime streaming.
    core.refresh_composer(&fixture.connection, &key, &fixture.agent, 0)
        .await;
    let reconnected = core
        .chat_clients
        .lock()
        .await
        .get(&AgentKey::new("owned-host", &fixture.agent))
        .cloned()
        .expect("reconnected chat client");
    assert_ne!(reconnected.id(), first_client_id);
    assert_eq!(
        core.read_live(&key, |live| live.runtime_client_id),
        Some(Some(reconnected.id()))
    );
    reconnected
        .request("fixture/resolved", json!({}))
        .await
        .unwrap();
    for event in [
        json!({"method":"turn/started","params":{"threadId":THREAD,"turn":{"id":"turn-next"}}}),
        json!({"method":"item/started","params":{"threadId":THREAD,"turnId":"turn-next","item":{"id":"msg-recovered","type":"agentMessage","phase":"final_answer"}}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":THREAD,"turnId":"turn-next","itemId":"msg-recovered","delta":"Back online"}}),
    ] {
        reconnected.request("fixture/notify", event).await.unwrap();
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot
            .conversation
            .iter()
            .any(|m| m.id == "msg-recovered" && m.text() == "Back online")
        {
            assert!(snapshot.composer.details.is_empty());
            break;
        }
        assert!(
            Instant::now() < deadline,
            "reconnected stream did not arrive"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    fixture.stop().await;
}

#[tokio::test]
async fn pi_provider_discovery_session_creation_activation_and_swarm_guard() {
    let fixture = Fixture::start("pi").await;
    let core = &fixture.core;
    let pi_provider = providers::Provider {
        id: "pi".into(),
        managed_chat: true,
        models: true,
        attachments: true,
        skills: true,
        usage: false,
        pause: false,
        terminal: false,
        release: true,
    };
    *lock(&fixture.providers) = vec![pi_provider.clone()];

    // Provider discovery via harness-scan populates snapshot.providers and discovers the pi harness agent.
    let discovered = core.fetch_agents(&fixture.connection).await.unwrap();
    assert_eq!(core.snapshot().providers, vec![pi_provider.clone()]);
    assert_eq!(discovered.len(), 1);
    assert_eq!(discovered[0].agent.as_deref(), Some("pi"));
    assert_eq!(discovered[0].pane_id, format!("kite-harness-{THREAD}"));

    // Creating a pi session persists it in the catalog and auto-activates it as a managed provider.
    let opened_agent = json!({
        "terminal_id": format!("kite-harness-{NEW_THREAD}"),
        "pane_id": format!("kite-harness-{NEW_THREAD}"),
        "workspace_id": "kite-harness",
        "tab_id": "kite-harness:1",
        "agent": "pi",
        "agent_status": "working",
        "revision": 1,
        "launch_pending": true
    });
    *lock(&fixture.opened) = opened_agent;
    core.create_session("pi".into(), "/home/fixture/repo".into(), "Pi Task".into())
        .await
        .unwrap();

    let snapshot = core.snapshot();
    let session_id = snapshot.selected_session.clone().unwrap();
    let session = snapshot
        .sessions
        .iter()
        .find(|row| row.id == session_id)
        .unwrap();
    assert_eq!(session.provider, "pi");
    assert_eq!(session.title, "Pi Task");
    assert_eq!(
        snapshot.selected_agent.as_deref(),
        Some(format!("kite-harness-{NEW_THREAD}").as_str())
    );

    // Once the pi harness reports its thread, the managed composer connects to it.
    let mut ready_agent = fixture.agent.clone();
    ready_agent.terminal_id = format!("kite-harness-{NEW_THREAD}");
    ready_agent.pane_id = format!("kite-harness-{NEW_THREAD}");
    ready_agent.agent_session.as_mut().unwrap().value = NEW_THREAD.into();
    let mut catalog: kite_agent::sessions::Catalog =
        serde_json::from_value(lock(&fixture.catalog).clone()).unwrap();
    catalog.revision += 1;
    let row = catalog
        .sessions
        .iter_mut()
        .find(|r| r.id == session_id)
        .unwrap();
    row.terminal_id = ready_agent.terminal_id.clone();
    row.reference = ready_agent.agent_session.clone();
    *lock(&fixture.catalog) = serde_json::to_value(&catalog).unwrap();
    core.install_catalog("owned-host", &catalog).unwrap();
    let conversation = ConversationKey::new("owned-host", &session_id);
    core.select(Some(conversation.clone()), |s| {
        s.agents = vec![ready_agent.clone()];
    });
    core.refresh_composer(&fixture.connection, &conversation, &ready_agent, 0)
        .await;
    assert!(core.snapshot().composer.ready);

    // Pi must not falsely claim Antigravity-only Swarm support.
    let swarm_err = core
        .antigravity_swarm("owned-host".into(), session_id, None, None)
        .await
        .unwrap_err();
    assert!(
        swarm_err
            .to_string()
            .contains("swarm panel is only available for Antigravity sessions"),
        "unexpected swarm error: {swarm_err}"
    );
    fixture.stop().await;
}

type InitializeGate = (Arc<Notify>, Arc<Notify>);

#[derive(Clone)]
enum ResumeAction {
    NoRollout,
    Gate(InitializeGate),
}

struct MultiProxyPeer {
    threads: Vec<String>,
    open_proxies: Arc<std::sync::atomic::AtomicUsize>,
    total_proxy_opens: Arc<std::sync::atomic::AtomicUsize>,
    channels: BTreeMap<ChannelId, (String, Vec<u8>)>,
    proxy_channels: Arc<Mutex<BTreeSet<ChannelId>>>,
    proxy_handles: Arc<Mutex<BTreeMap<String, (ChannelId, russh::server::Handle)>>>,
    initialize_gates: Arc<Mutex<BTreeMap<String, InitializeGate>>>,
    resume_scripts: Arc<Mutex<BTreeMap<String, std::collections::VecDeque<ResumeAction>>>>,
    catalog: Arc<Mutex<Value>>,
    terminal_api_barrier: Arc<Mutex<Option<Arc<tokio::sync::Barrier>>>>,
}

impl server::Handler for MultiProxyPeer {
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

    async fn channel_close(
        &mut self,
        channel: ChannelId,
        _: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        self.channels.remove(&channel);
        if lock(&self.proxy_channels).remove(&channel) {
            self.open_proxies.fetch_sub(1, Ordering::SeqCst);
        }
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
            return finish(
                session,
                channel,
                json!({"api":1,"backendProtocol":kite_agent::composer::BACKEND_PROTOCOL,"harnessApi":2,"terminalBridgeApi":2,"terminalBackend":"herdr_core"}),
            );
        }
        if command.contains("session-facts") {
            return finish_bytes(session, channel, gzip_json(&json!({"facts":[]})));
        }
        if command.contains(" resources") {
            return finish_bytes(
                session,
                channel,
                gzip_json(&json!(crate::resources::HostResources::default())),
            );
        }
        if command.contains("catalog-read") {
            let catalog = lock(&self.catalog).clone();
            return finish_bytes(session, channel, encode_catalog_read(&command, &catalog));
        }
        if command.contains("catalog-watch") || command.contains("catalog-note") {
            self.channels.insert(channel, (command, vec![]));
            return Ok(());
        }
        if command.ends_with("catalog-write") {
            self.channels.insert(channel, (command, vec![]));
            return Ok(());
        }
        if command.contains("catalog-archive") {
            let id = command
                .split("catalog-archive --id '")
                .nth(1)
                .and_then(|rest| rest.split('\'').next())
                .unwrap_or("");
            let archived = command.contains("--archived true");
            let mut catalog = lock(&self.catalog).clone();
            let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
            let updated = catalog["sessions"]
                .as_array_mut()
                .and_then(|rows| rows.iter_mut().find(|r| r["id"].as_str() == Some(id)))
                .map(|row| {
                    row["archived"] = json!(archived);
                    row.clone()
                });
            if let Some(record) = updated {
                catalog["revision"] = json!(next_rev);
                *lock(&self.catalog) = catalog;
                return finish(
                    session,
                    channel,
                    json!({"record": record, "revision": next_rev}),
                );
            }
            return finish(session, channel, Value::Null);
        }
        if let Some(id) = command
            .split("session-delete --id '")
            .nth(1)
            .and_then(|rest| rest.split('\'').next())
        {
            let mut catalog = lock(&self.catalog);
            let mut response = catalog.clone();
            let rows = response["sessions"].as_array_mut().unwrap();
            let count = rows.len();
            rows.retain(|record| record["id"] != id);
            if rows.len() != count {
                response["revision"] = json!(catalog["revision"].as_u64().unwrap() + 1);
                *catalog = response.clone();
            }
            return finish(session, channel, response);
        }
        if command.contains("backend history ") {
            session.data(channel, b"kite-history-pending-v1\n".to_vec())?;
            return close_exec(session, channel, 0);
        }
        if command.ends_with("harness-scan") {
            let agents: Vec<_> = self
                .threads
                .iter()
                .map(|t| MultiProxyFixture::make_agent_json(t))
                .collect();
            return finish(session, channel, json!({"providers":[],"agents":agents}));
        }
        if command.contains("terminal-api") {
            self.channels.insert(channel, (command, vec![]));
            return Ok(());
        }
        assert!(
            command.contains("proxy --pane"),
            "unexpected command {command}"
        );
        lock(&self.proxy_channels).insert(channel);
        self.open_proxies.fetch_add(1, Ordering::SeqCst);
        self.total_proxy_opens.fetch_add(1, Ordering::SeqCst);
        if let Some(thread) = self.threads.iter().find(|t| command.contains(t.as_str())) {
            lock(&self.proxy_handles).insert(thread.clone(), (channel, session.handle()));
        }
        self.channels.insert(channel, (command, vec![]));
        Ok(())
    }

    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let (command, buffer) = self.channels.get_mut(&channel).unwrap();
        let command = command.clone();
        buffer.extend_from_slice(data);
        if command.contains("catalog-watch") {
            return Ok(());
        }
        if command.contains("catalog-note") {
            if let Ok(req) = serde_json::from_slice::<Value>(buffer) {
                let id = command
                    .split("catalog-note --id '")
                    .nth(1)
                    .and_then(|rest| rest.split('\'').next())
                    .unwrap_or("");
                let mut catalog = lock(&self.catalog).clone();
                let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                let updated = catalog["sessions"]
                    .as_array_mut()
                    .and_then(|rows| rows.iter_mut().find(|r| r["id"].as_str() == Some(id)))
                    .map(|row| {
                        if let Some(preview) = req["preview"].as_str() {
                            row["preview"] = json!(preview);
                        }
                        if req["activity"].as_bool() == Some(true) {
                            let prev = row["updated_ms"].as_i64().unwrap_or(0);
                            let now_ms = std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .unwrap()
                                .as_millis() as i64;
                            row["updated_ms"] = json!(prev.max(now_ms));
                        }
                        if let Some(title) = req["title"].as_str()
                            && row["automatic_title"].as_bool().unwrap_or(false)
                            && row["title"] == ""
                        {
                            row["title"] = json!(title);
                        }
                        row.clone()
                    });
                if let Some(record) = updated {
                    catalog["revision"] = json!(next_rev);
                    *lock(&self.catalog) = catalog;
                    return finish(
                        session,
                        channel,
                        json!({"record": record, "revision": next_rev}),
                    );
                }
                return finish(session, channel, Value::Null);
            }
            return Ok(());
        }
        if command.ends_with("catalog-write") {
            if let Ok(mut catalog) = serde_json::from_slice::<Value>(buffer) {
                catalog["revision"] = json!(catalog["revision"].as_u64().unwrap() + 1);
                *lock(&self.catalog) = catalog.clone();
                return finish(session, channel, catalog);
            }
            return Ok(());
        }
        while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
            let line: Vec<_> = buffer.drain(..=end).collect();
            let request: Value = serde_json::from_slice(&line).unwrap();
            if command.contains("terminal-api") {
                let result = match request["method"].as_str().unwrap() {
                    "ping" => json!({"type":"pong","version":"fixture"}),
                    "agent.list" => json!({"type":"agent_list","agents":[]}),
                    other => panic!("unexpected terminal-api method {other}"),
                };
                let reply = json!({"id": request["id"], "result": result});
                if let Some(barrier) = lock(&self.terminal_api_barrier).clone() {
                    let handle = session.handle();
                    tokio::spawn(async move {
                        barrier.wait().await;
                        let _ = handle
                            .data(channel, format!("{reply}\n").into_bytes())
                            .await;
                        let _ = handle.exit_status_request(channel, 0).await;
                        let _ = handle.eof(channel).await;
                        let _ = handle.close(channel).await;
                    });
                    return Ok(());
                }
                return finish(session, channel, reply);
            }
            let Some(method) = request["method"].as_str() else {
                continue;
            };
            if method == "initialized" {
                continue;
            }
            if method == "initialize" {
                let gate = lock(&self.initialize_gates)
                    .iter()
                    .find(|(key, _)| command.contains(key.as_str()))
                    .map(|(_, pair)| pair.clone());
                if let Some((started, release)) = gate {
                    let handle = session.handle();
                    let reply = json!({
                        "id": request["id"],
                        "result": {"serverInfo":{"name":"multi-proxy-fixture"}}
                    });
                    tokio::spawn(async move {
                        started.notify_one();
                        release.notified().await;
                        let _ = handle
                            .data(channel, format!("{reply}\n").into_bytes())
                            .await;
                    });
                    continue;
                }
            }
            if method == "thread/resume" {
                let thread = request["params"]["threadId"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                let action = lock(&self.resume_scripts)
                    .get_mut(&thread)
                    .and_then(|queue| queue.pop_front());
                match action {
                    Some(ResumeAction::NoRollout) => {
                        send(
                            session,
                            channel,
                            json!({"id": request["id"], "error": "no rollout found for thread id"}),
                        )?;
                        continue;
                    }
                    Some(ResumeAction::Gate((started, release))) => {
                        let handle = session.handle();
                        let reply = json!({
                            "id": request["id"],
                            "result": {"thread": {"id": thread, "status": {"type": "active"}}}
                        });
                        tokio::spawn(async move {
                            started.notify_one();
                            release.notified().await;
                            let _ = handle
                                .data(channel, format!("{reply}\n").into_bytes())
                                .await;
                        });
                        continue;
                    }
                    None => {}
                }
            }
            let result = match method {
                "initialize" => json!({"serverInfo":{"name":"multi-proxy-fixture"}}),
                "model/list" => json!({
                    "data": [{
                        "model": "fixture",
                        "displayName": "Fixture",
                        "description": "",
                        "hidden": false,
                        "isDefault": true,
                        "defaultReasoningEffort": "high",
                        "supportedReasoningEfforts": [{"reasoningEffort":"high","description":"High"}],
                        "inputModalities": ["text"]
                    }],
                    "nextCursor": null
                }),
                "thread/loaded/list" => json!({"data": self.threads}),
                "config/read" => json!({
                    "config": {
                        "model": "fixture",
                        "model_reasoning_effort": "high",
                        "session_settings": []
                    }
                }),
                "thread/resume" => {
                    let thread = request["params"]["threadId"].as_str().unwrap_or_default();
                    json!({"thread": {"id": thread, "status": {"type": "idle"}}})
                }
                "thread/turns/list" => json!({"data": []}),
                "fixture/notify" => {
                    send(session, channel, request["params"].clone())?;
                    json!({})
                }
                "fixture/close" => {
                    send(session, channel, json!({"id": request["id"], "result": {}}))?;
                    if lock(&self.proxy_channels).remove(&channel) {
                        self.open_proxies.fetch_sub(1, Ordering::SeqCst);
                    }
                    return close_exec(session, channel, 0);
                }
                other => panic!("unexpected multi-proxy method {other}"),
            };
            send(
                session,
                channel,
                json!({"id": request["id"], "result": result}),
            )?;
        }
        Ok(())
    }
}

struct MultiProxyFixture {
    core: Arc<AppCore>,
    connection: Arc<Connected>,
    open_proxies: Arc<std::sync::atomic::AtomicUsize>,
    total_proxy_opens: Arc<std::sync::atomic::AtomicUsize>,
    proxy_channels: Arc<Mutex<BTreeSet<ChannelId>>>,
    proxy_handles: Arc<Mutex<BTreeMap<String, (ChannelId, russh::server::Handle)>>>,
    initialize_gates: Arc<Mutex<BTreeMap<String, InitializeGate>>>,
    resume_scripts: Arc<Mutex<BTreeMap<String, std::collections::VecDeque<ResumeAction>>>>,
    terminal_api_barrier: Arc<Mutex<Option<Arc<tokio::sync::Barrier>>>>,
    _directory: tempfile::TempDir,
    server: JoinHandle<()>,
}

impl MultiProxyFixture {
    async fn start(threads: &[&str]) -> Self {
        let open_proxies = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let total_proxy_opens = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let proxy_channels = Arc::new(Mutex::new(BTreeSet::new()));
        let proxy_handles = Arc::new(Mutex::new(BTreeMap::new()));
        let initialize_gates = Arc::new(Mutex::new(BTreeMap::new()));
        let resume_scripts = Arc::new(Mutex::new(BTreeMap::new()));
        let catalog = Arc::new(Mutex::new(json!({"revision":1,"now_ms":1,"sessions":[]})));
        let terminal_api_barrier = Arc::new(Mutex::new(None));
        let host_key = PrivateKey::from(Ed25519Keypair::from_seed(&[21; 32]));
        let config = Arc::new(server::Config {
            keys: vec![host_key],
            ..Default::default()
        });
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let thread_list: Vec<String> = threads.iter().map(|t| (*t).to_owned()).collect();
        let peer_open = open_proxies.clone();
        let peer_total_opens = total_proxy_opens.clone();
        let peer_channels = proxy_channels.clone();
        let peer_handles = proxy_handles.clone();
        let peer_gates = initialize_gates.clone();
        let peer_resumes = resume_scripts.clone();
        let peer_catalog = catalog.clone();
        let peer_barrier = terminal_api_barrier.clone();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let peer = MultiProxyPeer {
                threads: thread_list,
                open_proxies: peer_open,
                total_proxy_opens: peer_total_opens,
                channels: BTreeMap::new(),
                proxy_channels: peer_channels,
                proxy_handles: peer_handles,
                initialize_gates: peer_gates,
                resume_scripts: peer_resumes,
                catalog: peer_catalog,
                terminal_api_barrier: peer_barrier,
            };
            let _ = russh::server::run_stream(config, socket, peer)
                .await
                .unwrap()
                .await;
        });
        let target = Target {
            host: "127.0.0.1".into(),
            port,
            username: "fixture".into(),
        };
        let ssh = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );
        let core = AppCore::with_auth(
            Arc::new(Secrets::default()),
            Arc::new(ObserverSink),
            AuthRegistry::loopback_for_test(),
        );
        let directory = tempfile::tempdir().unwrap();
        *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
        let connection = Arc::new(Connected {
            machine: None,
            generation: 0,
            host: Host {
                id: "pool-host".into(),
                host: "127.0.0.1".into(),
                port,
                username: "fixture".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            },
            ssh: ssh.clone(),
            terminal: TerminalClient::HerdrCore(Arc::new(TerminalApi::new(
                ssh,
                "/fixture/herdr-core",
            ))),
            version: None,
            path: None,
            capability: None,
            provider_scan: Mutex::new(ProviderScanState::default()),
        });
        *lock(&core.connected) = Some(connection.clone());
        Self {
            core,
            connection,
            open_proxies,
            total_proxy_opens,
            proxy_channels,
            proxy_handles,
            initialize_gates,
            resume_scripts,
            terminal_api_barrier,
            _directory: directory,
            server,
        }
    }

    fn script_resume(&self, thread: &str, actions: Vec<ResumeAction>) {
        lock(&self.resume_scripts).insert(thread.to_owned(), actions.into());
    }

    fn gate_initialize(&self, thread: &str) -> InitializeGate {
        let pair = (Arc::new(Notify::new()), Arc::new(Notify::new()));
        lock(&self.initialize_gates).insert(thread.to_owned(), pair.clone());
        pair
    }

    async fn push_server_event(&self, thread: &str, event: Value) {
        let (channel, handle) = lock(&self.proxy_handles)
            .get(thread)
            .cloned()
            .expect("proxy handle registered");
        let _ = handle
            .data(channel, format!("{event}\n").into_bytes())
            .await;
    }

    async fn close_proxy_from_server(&self, thread: &str) {
        let (channel, handle) = lock(&self.proxy_handles)
            .get(thread)
            .cloned()
            .expect("proxy handle registered");
        if lock(&self.proxy_channels).remove(&channel) {
            self.open_proxies.fetch_sub(1, Ordering::SeqCst);
        }
        let _ = handle.exit_status_request(channel, 0).await;
        let _ = handle.eof(channel).await;
        let _ = handle.close(channel).await;
    }

    fn make_agent_json(thread: &str) -> Value {
        json!({
            "terminal_id": format!("kite-harness-{thread}"),
            "name": "dsh",
            "agent": "dsh",
            "title": thread,
            "agent_status": "idle",
            "workspace_id": "kite-harness",
            "tab_id": "kite-harness",
            "pane_id": format!("kite-harness-{thread}"),
            "cwd": "/owned",
            "revision": 1,
            "launch_pending": false,
            "interactive_ready": true,
            "state_change_seq": 1,
            "agent_session": {
                "source": "kite:harness",
                "agent": "dsh",
                "kind": "id",
                "value": thread
            }
        })
    }

    fn make_agent(thread: &str) -> Agent {
        serde_json::from_value(Self::make_agent_json(thread)).unwrap()
    }

    async fn wait_open_proxies(&self, expected: usize) {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if self.open_proxies.load(Ordering::SeqCst) == expected {
                return;
            }
            assert!(
                Instant::now() < deadline,
                "expected {expected} open proxy channels, got {}",
                self.open_proxies.load(Ordering::SeqCst)
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    async fn stop(self) {
        let _ = self.connection.ssh.close().await;
        self.server.abort();
    }
}

#[tokio::test]
async fn closed_chat_clients_are_pruned_by_refresh_composer_and_session_activity() {
    let t_a = "11111111-1111-1111-1111-111111111111";
    let t_b = "22222222-2222-2222-2222-222222222222";
    let t_c = "33333333-3333-3333-3333-333333333333";
    let fixture = MultiProxyFixture::start(&[t_a, t_b, t_c]).await;
    let core = &fixture.core;
    let agents = [
        MultiProxyFixture::make_agent(t_a),
        MultiProxyFixture::make_agent(t_b),
        MultiProxyFixture::make_agent(t_c),
    ];
    let conv = |agent: &Agent| ConversationKey::new("pool-host", &agent.terminal_id);
    let akey = |agent: &Agent| AgentKey::new("pool-host", agent);

    // Connect A and B.
    core.select(Some(conv(&agents[0])), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.to_vec();
    });
    core.refresh_composer(&fixture.connection, &conv(&agents[0]), &agents[0], 0)
        .await;
    core.select(Some(conv(&agents[1])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[1]), &agents[1], 0)
        .await;
    assert_eq!(core.chat_clients.lock().await.len(), 2);

    // Close unselected A from the server, then verify refresh_session_activity prunes it.
    let client_a = core
        .chat_clients
        .lock()
        .await
        .get(&akey(&agents[0]))
        .cloned()
        .unwrap();
    client_a.request("fixture/close", json!({})).await.unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while !client_a.is_closed() {
        assert!(Instant::now() < deadline, "client A did not mark closed");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    drop(client_a);

    core.refresh_session_activity(&fixture.connection, 0).await;
    {
        let clients = core.chat_clients.lock().await;
        assert!(!clients.contains_key(&akey(&agents[0])));
        assert!(clients.contains_key(&akey(&agents[1])));
        assert_eq!(clients.len(), 1);
    }

    // Connect C, close it from the server, switch back to B, and verify refresh_composer prunes C.
    core.select(Some(conv(&agents[2])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[2]), &agents[2], 0)
        .await;
    let client_c = core
        .chat_clients
        .lock()
        .await
        .get(&akey(&agents[2]))
        .cloned()
        .unwrap();
    client_c.request("fixture/close", json!({})).await.unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while !client_c.is_closed() {
        assert!(Instant::now() < deadline, "client C did not mark closed");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    drop(client_c);

    core.select(Some(conv(&agents[1])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[1]), &agents[1], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert!(!clients.contains_key(&akey(&agents[2])));
        assert!(clients.contains_key(&akey(&agents[1])));
        assert_eq!(clients.len(), 1);
    }
    fixture.wait_open_proxies(1).await;
    fixture.stop().await;
}

#[tokio::test]
async fn chat_clients_lru_evicts_unselected_idle_clients_past_cap() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let t2 = "22222222-2222-2222-2222-222222222222";
    let t3 = "33333333-3333-3333-3333-333333333333";
    let t4 = "44444444-4444-4444-4444-444444444444";
    let t5 = "55555555-5555-5555-5555-555555555555";
    let fixture = MultiProxyFixture::start(&[t1, t2, t3, t4, t5]).await;
    let core = &fixture.core;
    let agents = [
        MultiProxyFixture::make_agent(t1),
        MultiProxyFixture::make_agent(t2),
        MultiProxyFixture::make_agent(t3),
        MultiProxyFixture::make_agent(t4),
        MultiProxyFixture::make_agent(t5),
    ];
    let conv = |agent: &Agent| ConversationKey::new("pool-host", &agent.terminal_id);
    let akey = |agent: &Agent| AgentKey::new("pool-host", agent);

    // Connect 1, 2, 3 (fills MAX_CHAT_CLIENTS = 3).
    core.select(Some(conv(&agents[0])), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.to_vec();
    });
    for agent in &agents[0..3] {
        core.select(Some(conv(agent)), |_| {});
        core.refresh_composer(&fixture.connection, &conv(agent), agent, 0)
            .await;
    }
    assert_eq!(core.chat_clients.lock().await.len(), MAX_CHAT_CLIENTS);
    fixture.wait_open_proxies(MAX_CHAT_CLIENTS).await;

    // Re-selecting agent 1 bumps its LRU recency so agent 2 is now the oldest.
    core.select(Some(conv(&agents[0])), |_| {});

    // Selecting and connecting agent 4 must evict agent 2 (not agent 1!).
    core.select(Some(conv(&agents[3])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[3]), &agents[3], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), MAX_CHAT_CLIENTS);
        assert!(clients.contains_key(&akey(&agents[0])));
        assert!(!clients.contains_key(&akey(&agents[1])));
        assert!(clients.contains_key(&akey(&agents[2])));
        assert!(clients.contains_key(&akey(&agents[3])));
    }
    fixture.wait_open_proxies(MAX_CHAT_CLIENTS).await;

    // Selecting and connecting agent 5 must evict agent 3 (oldest remaining).
    core.select(Some(conv(&agents[4])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), MAX_CHAT_CLIENTS);
        assert!(clients.contains_key(&akey(&agents[0])));
        assert!(!clients.contains_key(&akey(&agents[2])));
        assert!(clients.contains_key(&akey(&agents[3])));
        assert!(clients.contains_key(&akey(&agents[4])));
    }
    fixture.wait_open_proxies(MAX_CHAT_CLIENTS).await;
    fixture.stop().await;
}

#[tokio::test]
async fn chat_clients_eviction_protects_selected_approval_question_and_active_turn() {
    let t_approval = "11111111-1111-1111-1111-111111111111";
    let t_question = "22222222-2222-2222-2222-222222222222";
    let t_active = "33333333-3333-3333-3333-333333333333";
    let t_idle = "44444444-4444-4444-4444-444444444444";
    let t_selected = "55555555-5555-5555-5555-555555555555";
    let fixture =
        MultiProxyFixture::start(&[t_approval, t_question, t_active, t_idle, t_selected]).await;
    let core = &fixture.core;
    let agents = [
        MultiProxyFixture::make_agent(t_approval),
        MultiProxyFixture::make_agent(t_question),
        MultiProxyFixture::make_agent(t_active),
        MultiProxyFixture::make_agent(t_idle),
        MultiProxyFixture::make_agent(t_selected),
    ];
    let conv = |agent: &Agent| ConversationKey::new("pool-host", &agent.terminal_id);
    let akey = |agent: &Agent| AgentKey::new("pool-host", agent);

    core.select(Some(conv(&agents[0])), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.to_vec();
    });

    // 1. Connect approval client and emit pending approval.
    core.refresh_composer(&fixture.connection, &conv(&agents[0]), &agents[0], 0)
        .await;
    let approval_client = core
        .chat_clients
        .lock()
        .await
        .get(&akey(&agents[0]))
        .cloned()
        .unwrap();
    approval_client
        .request(
            "fixture/notify",
            json!({"id":"perm-1","method":"item/commandExecution/requestApproval","params":{"threadId":t_approval,"turnId":"turn-a","toolName":"bash","command":"ls","cwd":"/owned","availableDecisions":["accept","decline"]}}),
        )
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while approval_client.runtime().approval().is_none() {
        assert!(Instant::now() < deadline, "approval did not arrive");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // 2. Connect question client and emit pending question.
    core.select(Some(conv(&agents[1])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[1]), &agents[1], 0)
        .await;
    let question_client = core
        .chat_clients
        .lock()
        .await
        .get(&akey(&agents[1]))
        .cloned()
        .unwrap();
    question_client
        .request(
            "fixture/notify",
            json!({"id":"q-1","method":"item/tool/requestUserInput","params":{"threadId":t_question,"turnId":"turn-q","isBlocking":true,"questions":[{"id":"choice","header":"Pick","question":"Choose one","isOther":false,"options":[{"label":"Yes","description":"Yes"}]}]}}),
        )
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while question_client.runtime().question().is_none() {
        assert!(Instant::now() < deadline, "question did not arrive");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // 3. Connect active-turn client and start a turn.
    core.select(Some(conv(&agents[2])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[2]), &agents[2], 0)
        .await;
    let active_client = core
        .chat_clients
        .lock()
        .await
        .get(&akey(&agents[2]))
        .cloned()
        .unwrap();
    active_client
        .request(
            "fixture/notify",
            json!({"method":"turn/started","params":{"threadId":t_active,"turn":{"id":"turn-run"}}}),
        )
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while active_client.phase() == ResponseActivity::Idle {
        assert!(Instant::now() < deadline, "active turn did not start");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // 4. Connect an idle client (4th client, since first 3 are protected).
    core.select(Some(conv(&agents[3])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[3]), &agents[3], 0)
        .await;
    assert_eq!(core.chat_clients.lock().await.len(), 4);

    // 5. Select and connect a 5th client: only the unselected idle client (agents[3]) may be evicted;
    // approval, question, active-turn, and newly selected clients must all remain protected.
    core.select(Some(conv(&agents[4])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), 4);
        assert!(clients.contains_key(&akey(&agents[0])));
        assert!(clients.contains_key(&akey(&agents[1])));
        assert!(clients.contains_key(&akey(&agents[2])));
        assert!(!clients.contains_key(&akey(&agents[3])));
        assert!(clients.contains_key(&akey(&agents[4])));
    }
    fixture.wait_open_proxies(4).await;

    // 6. Once the active turn completes, refresh_session_activity must evict it back down to cap = 3,
    // while keeping selected, approval, and question clients intact.
    active_client
        .request(
            "fixture/notify",
            json!({"method":"turn/completed","params":{"threadId":t_active,"turn":{"id":"turn-run","status":"completed"}}}),
        )
        .await
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    while active_client.phase() != ResponseActivity::Idle {
        assert!(Instant::now() < deadline, "active turn did not complete");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    drop(active_client);
    drop(approval_client);
    drop(question_client);

    core.refresh_session_activity(&fixture.connection, 0).await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), MAX_CHAT_CLIENTS);
        assert!(clients.contains_key(&akey(&agents[0])));
        assert!(clients.contains_key(&akey(&agents[1])));
        assert!(!clients.contains_key(&akey(&agents[2])));
        assert!(clients.contains_key(&akey(&agents[4])));
    }
    fixture.wait_open_proxies(MAX_CHAT_CLIENTS).await;
    fixture.stop().await;
}

#[tokio::test]
async fn chat_clients_hard_cap_blocks_fifth_protected_proxy_without_starving_terminal_api() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let t2 = "22222222-2222-2222-2222-222222222222";
    let t3 = "33333333-3333-3333-3333-333333333333";
    let t4 = "44444444-4444-4444-4444-444444444444";
    let t5 = "55555555-5555-5555-5555-555555555555";
    let fixture = MultiProxyFixture::start(&[t1, t2, t3, t4, t5]).await;
    let core = &fixture.core;
    let agents = [
        MultiProxyFixture::make_agent(t1),
        MultiProxyFixture::make_agent(t2),
        MultiProxyFixture::make_agent(t3),
        MultiProxyFixture::make_agent(t4),
        MultiProxyFixture::make_agent(t5),
    ];
    let conv = |agent: &Agent| ConversationKey::new("pool-host", &agent.terminal_id);
    let akey = |agent: &Agent| AgentKey::new("pool-host", agent);

    core.select(Some(conv(&agents[0])), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.to_vec();
    });

    // Open 4 distinct protected chat clients (approval, question, and two active turns).
    for (idx, event) in [
        (
            0,
            json!({"id":"perm-1","method":"item/commandExecution/requestApproval","params":{"threadId":t1,"turnId":"turn-1","toolName":"bash","command":"ls","cwd":"/owned","availableDecisions":["accept","decline"]}}),
        ),
        (
            1,
            json!({"id":"q-1","method":"item/tool/requestUserInput","params":{"threadId":t2,"turnId":"turn-2","isBlocking":true,"questions":[{"id":"choice","header":"Pick","question":"Choose one","isOther":false,"options":[{"label":"Yes","description":"Yes"}]}]}}),
        ),
        (
            2,
            json!({"method":"turn/started","params":{"threadId":t3,"turn":{"id":"turn-3"}}}),
        ),
        (
            3,
            json!({"method":"turn/started","params":{"threadId":t4,"turn":{"id":"turn-4"}}}),
        ),
    ] {
        core.select(Some(conv(&agents[idx])), |_| {});
        core.refresh_composer(&fixture.connection, &conv(&agents[idx]), &agents[idx], 0)
            .await;
        let client = core
            .chat_clients
            .lock()
            .await
            .get(&akey(&agents[idx]))
            .cloned()
            .unwrap();
        client.request("fixture/notify", event).await.unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        while !client.has_protected_activity() {
            assert!(
                Instant::now() < deadline,
                "client {idx} did not become protected"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
    assert_eq!(core.chat_clients.lock().await.len(), MAX_OPEN_CHAT_CLIENTS);
    fixture.wait_open_proxies(MAX_OPEN_CHAT_CLIENTS).await;

    // Attempting to open a 5th proxy must fail fast with a capacity error and keep proxies at 4.
    core.select(Some(conv(&agents[4])), |_| {});
    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), MAX_OPEN_CHAT_CLIENTS);
        assert!(!clients.contains_key(&akey(&agents[4])));
        for agent in &agents[0..4] {
            assert!(clients.contains_key(&akey(agent)));
        }
    }
    fixture.wait_open_proxies(MAX_OPEN_CHAT_CLIENTS).await;
    let snapshot = core.snapshot();
    assert!(!snapshot.composer.ready);
    assert!(!snapshot.composer.loading);
    assert_eq!(snapshot.composer.details, CHAT_CLIENT_CAPACITY_ERROR);

    // 2 simultaneous terminal-api open_command RPCs must overlap at the server barrier and
    // succeed without starving behind the 4 open persistent chat proxies.
    *lock(&fixture.terminal_api_barrier) = Some(Arc::new(tokio::sync::Barrier::new(2)));
    let (a, b) = tokio::time::timeout(Duration::from_secs(2), async {
        tokio::try_join!(
            fixture.connection.terminal.agents(),
            fixture.connection.terminal.agents(),
        )
    })
    .await
    .expect("2 simultaneous terminal-api RPCs timed out under 4 open chat proxies")
    .expect("2 simultaneous terminal-api RPCs failed under 4 open chat proxies");
    *lock(&fixture.terminal_api_barrier) = None;
    assert!(a.is_empty() && b.is_empty());

    // Once one protected turn completes, retrying the 5th session evicts it and connects cleanly.
    {
        let client4 = core
            .chat_clients
            .lock()
            .await
            .get(&akey(&agents[3]))
            .cloned()
            .unwrap();
        client4
            .request(
                "fixture/notify",
                json!({"method":"turn/completed","params":{"threadId":t4,"turn":{"id":"turn-4","status":"completed"}}}),
            )
            .await
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        while client4.has_protected_activity() {
            assert!(Instant::now() < deadline, "client 4 did not become idle");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }

    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), MAX_OPEN_CHAT_CLIENTS);
        assert!(!clients.contains_key(&akey(&agents[3])));
        assert!(clients.contains_key(&akey(&agents[4])));
    }
    fixture.wait_open_proxies(MAX_OPEN_CHAT_CLIENTS).await;
    let snapshot = core.snapshot();
    assert!(snapshot.composer.ready);
    assert!(snapshot.composer.details.is_empty());

    // Also verify SSH-level PersistentStreamLimit propagation when 4 persistent SSH streams are
    // held outside `chat_clients` (e.g. during draining cancels): `refresh_composer` maps it to
    // `CHAT_CLIENT_CAPACITY_ERROR` without inserting a 5s failure backoff, and retries immediately
    // once a persistent permit frees.
    let retired = std::mem::take(&mut *core.chat_clients.lock().await);
    drop(retired);
    fixture.wait_open_proxies(0).await;
    let mut held_streams = Vec::new();
    for t in [t1, t2, t3, t4] {
        let cmd = composer::helper_command(&format!(
            "proxy --pane {}",
            composer::quote(&format!("kite-harness-{t}"))
        ));
        held_streams.push(
            fixture
                .connection
                .ssh
                .open_persistent_command(&cmd)
                .await
                .unwrap(),
        );
    }
    fixture.wait_open_proxies(4).await;

    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    assert!(
        !core
            .chat_clients
            .lock()
            .await
            .contains_key(&akey(&agents[4]))
    );
    assert!(
        !lock(&core.chat_failures).contains_key(&akey(&agents[4])),
        "PersistentStreamLimit must not insert a 5s chat_failures backoff"
    );
    let snapshot = core.snapshot();
    assert!(!snapshot.composer.ready);
    assert_eq!(snapshot.composer.details, CHAT_CLIENT_CAPACITY_ERROR);

    // Releasing one persistent SSH stream allows immediate retry without waiting 5s.
    held_streams.pop();
    fixture.wait_open_proxies(3).await;
    core.refresh_composer(&fixture.connection, &conv(&agents[4]), &agents[4], 0)
        .await;
    assert!(
        core.chat_clients
            .lock()
            .await
            .contains_key(&akey(&agents[4]))
    );
    assert!(core.snapshot().composer.ready);
    assert!(core.snapshot().composer.details.is_empty());
    drop(held_streams);
    fixture.stop().await;
}

#[tokio::test]
async fn peer_disconnect_pruning_preserves_final_failed_state_and_history_wake() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);
    let key = AgentKey::new("pool-host", &agent);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });
    core.update_live(&conversation, |live| {
        live.publish_conversation(
            vec![Arc::new(Item::new(
                "u-1".into(),
                Role::User,
                vec![Block::Text("hello".into())],
            ))],
            true,
        );
    });
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;

    // Drive the session into Responding with a streamed assistant message using server pushes so
    // no test variable ever holds an extra Arc<ChatClient>.
    for event in [
        json!({"method":"turn/started","params":{"threadId":t1,"turn":{"id":"turn-live"}}}),
        json!({"method":"item/started","params":{"threadId":t1,"turnId":"turn-live","item":{"id":"msg-live","type":"agentMessage","phase":"final_answer"}}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":t1,"turnId":"turn-live","itemId":"msg-live","delta":"Streaming..."}}),
    ] {
        fixture.push_server_event(t1, event).await;
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot.response_activity == ResponseActivity::Responding
            && snapshot
                .conversation
                .iter()
                .any(|m| m.id == "msg-live" && m.text() == "Streaming...")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "streamed delta was not published"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // Confirm ONLY `core.chat_clients` owns the strong `Arc<ChatClient>`.
    {
        let clients = core.chat_clients.lock().await;
        let only_ref = clients.get(&key).expect("chat client present");
        assert_eq!(Arc::strong_count(only_ref), 1);
    }

    let wake = core
        .read_live(&conversation, |live| live.history_wake.clone())
        .unwrap();
    let notified = wake.notified();
    tokio::pin!(notified);

    // Install a deterministic sync barrier inside watch_client_runtime so the server disconnect
    // and last-Arc<ChatClient> pruning are guaranteed to complete AFTER watcher enters the 33ms
    // Responding coalescing window and BEFORE watcher reads `observer.snapshot()`.
    let entered_coalesce = Arc::new(Notify::new());
    let proceed_after_coalesce = Arc::new(Notify::new());
    *lock(&core.runtime_watcher_hook) = Some(RuntimeWatcherHook {
        entered_coalesce: entered_coalesce.clone(),
        proceed_after_coalesce: proceed_after_coalesce.clone(),
    });

    // Push a fresh delta and wait deterministically until watcher enters the 33ms window.
    fixture
        .push_server_event(
            t1,
            json!({"method":"item/agentMessage/delta","params":{"threadId":t1,"turnId":"turn-live","itemId":"msg-live","delta":" more"}}),
        )
        .await;
    tokio::time::timeout(Duration::from_secs(2), entered_coalesce.notified())
        .await
        .expect("watcher did not enter Responding coalescing window");

    // Close the proxy channel from the server, wait for `is_closed()` without cloning the Arc,
    // and prune + drop the ONE AND ONLY `Arc<ChatClient>` BEFORE letting the watcher proceed.
    fixture.close_proxy_from_server(t1).await;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let retired = {
            let mut clients = core.chat_clients.lock().await;
            if clients.get(&key).is_some_and(|c| c.is_closed()) {
                Some(core.prune_closed_chat_clients(&mut clients))
            } else {
                None
            }
        };
        if let Some(retired) = retired {
            assert_eq!(retired.len(), 1);
            assert_eq!(Arc::strong_count(&retired[0]), 1);
            drop(retired);
            break;
        }
        assert!(Instant::now() < deadline, "client did not mark closed");
        tokio::task::yield_now().await;
    }
    assert!(core.chat_clients.lock().await.is_empty());

    // Release the watcher after the last `Arc<ChatClient>` is already gone: atomic
    // `observer.snapshot()` must still deliver Failed, clear the temporary streamed message,
    // record "chat connection closed", and wake `history_wake`.
    proceed_after_coalesce.notify_one();
    tokio::time::timeout(Duration::from_secs(2), notified)
        .await
        .expect("peer disconnect must wake history_wake after client pruning");
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot.response_activity == ResponseActivity::Failed
            && snapshot.conversation.len() == 1
            && snapshot.composer.details.contains("chat connection closed")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "final disconnect state not delivered: activity={:?}, len={}, details={:?}",
            snapshot.response_activity,
            snapshot.conversation.len(),
            snapshot.composer.details
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    fixture.wait_open_proxies(0).await;
    fixture.stop().await;
}

#[tokio::test]
async fn stalled_chat_connect_does_not_block_healthy_sessions_and_discards_stale_result() {
    let t_slow = "11111111-1111-1111-1111-111111111111";
    let t_healthy = "22222222-2222-2222-2222-222222222222";
    let t_stale = "33333333-3333-3333-3333-333333333333";
    let fixture = MultiProxyFixture::start(&[t_slow, t_healthy, t_stale]).await;
    let core = &fixture.core;
    let slow_agent = MultiProxyFixture::make_agent(t_slow);
    let healthy_agent = MultiProxyFixture::make_agent(t_healthy);
    let stale_agent = MultiProxyFixture::make_agent(t_stale);
    let conv = |agent: &Agent| ConversationKey::new("pool-host", &agent.terminal_id);
    let akey = |agent: &Agent| AgentKey::new("pool-host", agent);

    // 1. Connect healthy session B first and stage a pending RPC approval on it.
    core.select(Some(conv(&healthy_agent)), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![
            slow_agent.clone(),
            healthy_agent.clone(),
            stale_agent.clone(),
        ];
    });
    core.refresh_composer(
        &fixture.connection,
        &conv(&healthy_agent),
        &healthy_agent,
        0,
    )
    .await;
    assert_eq!(core.chat_clients.lock().await.len(), 1);
    fixture.wait_open_proxies(1).await;
    fixture
        .push_server_event(
            t_healthy,
            json!({"id":"perm-b","method":"item/commandExecution/requestApproval","params":{"threadId":t_healthy,"turnId":"turn-b","toolName":"bash","command":"echo ok","cwd":"/owned","availableDecisions":["accept","decline"]}}),
        )
        .await;
    let deadline = Instant::now() + Duration::from_secs(2);
    let approval_id = loop {
        if let Some(approval) = core.snapshot().approval {
            break approval.id;
        }
        assert!(
            Instant::now() < deadline,
            "healthy session approval did not arrive"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    };

    // 2. Stall session A inside ChatClient::connect (initialize handshake gated).
    let (slow_started, slow_release) = fixture.gate_initialize(t_slow);
    let slow_task_1 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_a = conv(&slow_agent);
        let agent_a = slow_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_a, &agent_a, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), slow_started.notified())
        .await
        .expect("session A did not reach initialize handshake");

    // Launch a concurrent duplicate refresh_composer for A (must deduplicate and wait).
    let slow_task_2 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_a = conv(&slow_agent);
        let agent_a = slow_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_a, &agent_a, 0).await;
        })
    };

    // While A is stalled inside connect, healthy session B must complete background refresh,
    // composer refresh, and foreground respond_approval immediately without blocking.
    tokio::time::timeout(Duration::from_millis(500), async {
        core.refresh_session_activity(&fixture.connection, 0).await;
        core.refresh_composer(
            &fixture.connection,
            &conv(&healthy_agent),
            &healthy_agent,
            0,
        )
        .await;
        core.respond_approval(healthy_agent.terminal_id.clone(), approval_id, 0)
            .await
            .expect("respond_approval on healthy session B must succeed");
    })
    .await
    .expect("healthy session operations blocked behind stalled ChatClient::connect");
    assert!(core.snapshot().approval.is_none());

    // Same-key dedup: only 2 proxy channels open (B + single in-flight A).
    assert_eq!(fixture.open_proxies.load(Ordering::SeqCst), 2);

    // Unblock A and verify both A callers succeed with one shared proxy.
    slow_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), async {
        slow_task_1.await.unwrap();
        slow_task_2.await.unwrap();
    })
    .await
    .expect("deduplicated connect tasks did not complete");
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), 2);
        assert!(clients.contains_key(&akey(&slow_agent)));
        assert!(clients.contains_key(&akey(&healthy_agent)));
    }
    fixture.wait_open_proxies(2).await;

    // 3. Stall session C, cancel it (as archive/delete does) while connect is in flight, then
    // unblock: C's late ChatClient must be discarded without entering chat_clients or leaking.
    let (stale_started, stale_release) = fixture.gate_initialize(t_stale);
    let stale_task = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_c = conv(&stale_agent);
        let agent_c = stale_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_c, &agent_c, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), stale_started.notified())
        .await
        .expect("session C did not reach initialize handshake");
    {
        let _clients = core.chat_clients.lock().await;
        core.cancel_chat_connect(&akey(&stale_agent));
    }
    stale_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), stale_task)
        .await
        .expect("cancelled connect task did not finish")
        .unwrap();
    {
        let clients = core.chat_clients.lock().await;
        assert_eq!(clients.len(), 2);
        assert!(!clients.contains_key(&akey(&stale_agent)));
    }
    fixture.wait_open_proxies(2).await;
    fixture.stop().await;
}

#[tokio::test]
async fn same_key_waiter_exits_without_reconnecting_on_archive_and_delete() {
    let t_archive = "11111111-1111-1111-1111-111111111111";
    let t_delete = "22222222-2222-2222-2222-222222222222";
    let fixture = MultiProxyFixture::start(&[t_archive, t_delete]).await;
    let core = &fixture.core;
    let archive_agent = MultiProxyFixture::make_agent(t_archive);
    let delete_agent = MultiProxyFixture::make_agent(t_delete);
    let agents = vec![archive_agent.clone(), delete_agent.clone()];

    core.update(|s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.clone();
    });
    core.sync_sessions(
        &fixture.connection,
        &agents,
        0,
        &mut CatalogCache::default(),
    )
    .await
    .unwrap();
    let sessions = core.snapshot().sessions;
    let archive_session_id = sessions
        .iter()
        .find(|s| s.agent_id.as_deref() == Some(archive_agent.terminal_id.as_str()))
        .expect("archive session synced")
        .id
        .clone();
    let delete_session_id = sessions
        .iter()
        .find(|s| s.agent_id.as_deref() == Some(delete_agent.terminal_id.as_str()))
        .expect("delete session synced")
        .id
        .clone();

    // Part 1: archive_session cancels A1 and wakes same-key waiter A2 immediately without retry.
    let conv_a = ConversationKey::new("pool-host", &archive_session_id);
    core.select(Some(conv_a.clone()), |_| {});
    let (a_started, a_release) = fixture.gate_initialize(t_archive);
    let a1 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_a = conv_a.clone();
        let agent = archive_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_a, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), a_started.notified())
        .await
        .expect("A1 did not reach initialize handshake");
    let a2_waiting = Arc::new(Notify::new());
    *lock(&core.connect_wait_hook) = Some(a2_waiting.clone());
    let a2 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_a = conv_a.clone();
        let agent = archive_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_a, &agent, 0).await;
        })
    };
    // Wait deterministically until A2 has entered ConnectPlan::Wait before archiving.
    tokio::time::timeout(Duration::from_secs(2), a2_waiting.notified())
        .await
        .expect("A2 did not enter ConnectPlan::Wait");
    assert_eq!(fixture.total_proxy_opens.load(Ordering::SeqCst), 1);

    core.archive_session(archive_session_id, true)
        .await
        .unwrap();
    // Waiter A2 must wake promptly on ConnectOutcome::Cancelled and exit while A1 is still gated.
    tokio::time::timeout(Duration::from_millis(500), a2)
        .await
        .expect("A2 waiter did not wake promptly on archive_session")
        .unwrap();
    assert_eq!(
        fixture.total_proxy_opens.load(Ordering::SeqCst),
        1,
        "A2 must not launch a second proxy connect after archive cancel"
    );

    // Unblock A1: it must discard its late ChatClient and leave 0 open proxies.
    a_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), a1)
        .await
        .expect("cancelled A1 connect did not finish")
        .unwrap();
    assert!(core.chat_clients.lock().await.is_empty());
    assert_eq!(fixture.total_proxy_opens.load(Ordering::SeqCst), 1);
    fixture.wait_open_proxies(0).await;

    // Part 2: delete_session cancels B1 and wakes same-key waiter B2 immediately without retry.
    let conv_b = ConversationKey::new("pool-host", &delete_session_id);
    core.select(Some(conv_b.clone()), |_| {});
    let (b_started, b_release) = fixture.gate_initialize(t_delete);
    let b1 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_b = conv_b.clone();
        let agent = delete_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_b, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), b_started.notified())
        .await
        .expect("B1 did not reach initialize handshake");
    let b2_waiting = Arc::new(Notify::new());
    *lock(&core.connect_wait_hook) = Some(b2_waiting.clone());
    let b2 = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv_b = conv_b.clone();
        let agent = delete_agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv_b, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), b2_waiting.notified())
        .await
        .expect("B2 did not enter ConnectPlan::Wait");
    assert_eq!(fixture.total_proxy_opens.load(Ordering::SeqCst), 2);

    core.delete_session("pool-host".into(), delete_session_id)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_millis(500), b2)
        .await
        .expect("B2 waiter did not wake promptly on delete_session")
        .unwrap();
    assert_eq!(
        fixture.total_proxy_opens.load(Ordering::SeqCst),
        2,
        "B2 must not launch a second proxy connect after delete cancel"
    );

    b_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), b1)
        .await
        .expect("cancelled B1 connect did not finish")
        .unwrap();
    assert!(core.chat_clients.lock().await.is_empty());
    assert_eq!(fixture.total_proxy_opens.load(Ordering::SeqCst), 2);
    fixture.wait_open_proxies(0).await;
    fixture.stop().await;
}

#[tokio::test]
async fn stale_observe_thread_cannot_clobber_replacement_client_composer_or_watcher() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);
    let key = AgentKey::new("pool-host", &agent);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });
    core.update_live(&conversation, |live| {
        live.publish_conversation(
            vec![Arc::new(Item::new(
                "u-1".into(),
                Role::User,
                vec![Block::Text("hello".into())],
            ))],
            true,
        );
    });

    // Part 1 (Medium-03): Client dies during observe_thread() with no replacement yet ->
    // refresh_composer must prune it and MUST NOT mark Composer.ready = true.
    let (x_started, _x_release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    fixture.script_resume(
        t1,
        vec![
            ResumeAction::NoRollout,
            ResumeAction::Gate((x_started.clone(), _x_release.clone())),
        ],
    );
    let task_x = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), x_started.notified())
        .await
        .expect("client X did not reach observe_thread");
    fixture.close_proxy_from_server(t1).await;
    tokio::time::timeout(Duration::from_secs(2), task_x)
        .await
        .expect("task X did not exit after server close")
        .unwrap();
    assert!(!core.snapshot().composer.ready);
    assert!(core.chat_clients.lock().await.is_empty());
    fixture.wait_open_proxies(0).await;

    // Part 2 (Medium-02): Client A installs and blocks inside observe_thread(); A is replaced in
    // chat_clients by fresh Client B; then A's observe_thread() succeeds late -> B's composer,
    // runtime_client_id, and live stream watcher must stay intact and un-clobbered.
    let (a_started, a_release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    fixture.script_resume(
        t1,
        vec![
            ResumeAction::NoRollout,
            ResumeAction::Gate((a_started.clone(), a_release.clone())),
        ],
    );
    let task_a = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), a_started.notified())
        .await
        .expect("client A did not reach observe_thread");

    // Evict A from chat_clients (keeping A's proxy alive so its observe_thread stays pending) and
    // connect replacement Client B for the same AgentKey.
    let held_a = core
        .chat_clients
        .lock()
        .await
        .remove(&key)
        .expect("client A installed before observe_thread");
    let client_a_id = held_a.id();

    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;
    let client_b_id = core
        .chat_clients
        .lock()
        .await
        .get(&key)
        .expect("client B installed")
        .id();
    assert!(client_b_id > client_a_id);
    assert!(core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| live.runtime_client_id),
        Some(Some(client_b_id))
    );

    // Push a live delta on replacement Client B and confirm B's watcher publishes it.
    for event in [
        json!({"method":"turn/started","params":{"threadId":t1,"turn":{"id":"turn-b"}}}),
        json!({"method":"item/started","params":{"threadId":t1,"turnId":"turn-b","item":{"id":"msg-b","type":"agentMessage","phase":"final_answer"}}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":t1,"turnId":"turn-b","itemId":"msg-b","delta":"From B"}}),
    ] {
        fixture.push_server_event(t1, event).await;
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if core
            .snapshot()
            .conversation
            .iter()
            .any(|m| m.id == "msg-b" && m.text() == "From B")
        {
            break;
        }
        assert!(Instant::now() < deadline, "client B delta not published");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // Now unblock stale Client A's observe_thread() and let task A finish.
    a_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), task_a)
        .await
        .expect("stale task A did not finish")
        .unwrap();

    // Client B's chat_clients entry, composer, runtime_client_id, and live watcher must remain
    // completely intact.
    assert_eq!(
        core.chat_clients.lock().await.get(&key).map(|c| c.id()),
        Some(client_b_id)
    );
    assert!(core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| (
            live.runtime_client_id,
            live.runtime_job.as_ref().is_some_and(|j| !j.is_finished())
        )),
        Some((Some(client_b_id), true))
    );

    // Confirm B's watcher is still actively processing events after A exited.
    fixture
        .push_server_event(
            t1,
            json!({"method":"item/agentMessage/delta","params":{"threadId":t1,"turnId":"turn-b","itemId":"msg-b","delta":" + intact"}}),
        )
        .await;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if core
            .snapshot()
            .conversation
            .iter()
            .any(|m| m.id == "msg-b" && m.text() == "From B + intact")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "client B watcher stopped updating after stale task A finished"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    drop(held_a);
    fixture.wait_open_proxies(1).await;
    fixture.stop().await;
}

#[tokio::test]
async fn idle_eof_between_snapshot_and_ready_clears_composer_ready_unconditionally() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);
    let key = AgentKey::new("pool-host", &agent);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;
    assert!(core.snapshot().composer.ready);

    // Take an observer (zero Arc<ChatClient> retention) while client is in pure Idle phase with no
    // pending interactions, then reset live watcher/ready to re-enter the post-observe commit path.
    let mut test_obs = core
        .chat_clients
        .lock()
        .await
        .get(&key)
        .expect("client present")
        .observer();
    let (idle_state, initially_closed) = test_obs.snapshot();
    assert_eq!(idle_state.phase(), ResponseActivity::Idle);
    assert!(!idle_state.has_protected_activity());
    assert!(!initially_closed);
    let initial_history = idle_state.history_revision();

    core.update_live(&conversation, |live| {
        if let Some(job) = live.runtime_job.take() {
            job.abort();
        }
        live.runtime_client_id = None;
        live.composer.ready = false;
    });

    // Pause refresh_composer AFTER taking `(Idle, closed = false)` snapshot and BEFORE setting
    // `live.composer.ready = true` and spawning `watch_client_runtime`.
    let entered = Arc::new(Notify::new());
    let proceed = Arc::new(Notify::new());
    *lock(&core.post_snapshot_hook) = Some((entered.clone(), proceed.clone()));
    let refresh_task = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), entered.notified())
        .await
        .expect("refresh_composer did not reach post-snapshot hook");

    // Peer sends EOF while phase is pure Idle (stream/history revisions unchanged!) BEFORE
    // refresh_composer publishes `ready = true`.
    fixture.close_proxy_from_server(t1).await;
    tokio::time::timeout(
        Duration::from_secs(2),
        test_obs.wait_for_history_or_close(initial_history),
    )
    .await
    .expect("observer did not wake on Idle EOF");
    assert!(
        test_obs.snapshot().1,
        "client must be closed before release"
    );

    // Let refresh_composer resume into `update_live_deferred`: re-checking `observer.snapshot()`
    // under `state` lock must observe `fresh_closed == true`, keep `composer.ready == false`,
    // never spawn a dead watcher, and prune the dead client immediately.
    proceed.notify_one();
    tokio::time::timeout(Duration::from_secs(2), refresh_task)
        .await
        .expect("refresh_composer did not complete")
        .unwrap();
    assert!(!core.snapshot().composer.ready);
    assert!(core.chat_clients.lock().await.is_empty());
    assert_eq!(
        core.read_live(&conversation, |live| live.runtime_job.is_some()),
        Some(false)
    );
    fixture.wait_open_proxies(0).await;

    // Also verify pure Idle EOF after `ready = true` unconditionally wakes `watch_client_runtime`
    // via `(stream_rev, history_rev, false -> true)` and clears `composer.ready`.
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;
    assert!(core.snapshot().composer.ready);
    fixture.close_proxy_from_server(t1).await;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let ready = core.snapshot().composer.ready;
        let watcher_done = core
            .read_live(&conversation, |live| {
                live.runtime_job.as_ref().is_some_and(|j| j.is_finished())
            })
            .unwrap_or(false);
        if !ready && watcher_done {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "watch_client_runtime did not clear composer.ready after Idle EOF (ready={ready}, watcher_done={watcher_done})"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    fixture.wait_open_proxies(0).await;
    fixture.stop().await;
}

#[tokio::test]
async fn idle_eof_with_existing_watcher_before_update_live_never_restores_ready() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;
    assert!(core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| {
            live.runtime_job.as_ref().is_some_and(|j| !j.is_finished())
        }),
        Some(true)
    );

    // Keep the existing `watch_client_runtime` running. Pause a concurrent `refresh_composer`
    // AFTER its initial `(Idle, closed = false)` snapshot and BEFORE `update_live_deferred`, and
    // pause the existing watcher right AFTER it clears `ready = false` (while `!is_finished()`).
    let snap_entered = Arc::new(Notify::new());
    let snap_proceed = Arc::new(Notify::new());
    let watcher_cleared = Arc::new(Notify::new());
    let watcher_exit = Arc::new(Notify::new());
    *lock(&core.post_snapshot_hook) = Some((snap_entered.clone(), snap_proceed.clone()));
    *lock(&core.watcher_close_exit_hook) = Some((watcher_cleared.clone(), watcher_exit.clone()));

    let refresh_task = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), snap_entered.notified())
        .await
        .expect("refresh_composer did not reach post-snapshot hook");

    // Server sends EOF: existing watcher clears `ready = false` and pauses BEFORE exiting
    // (`!job.is_finished()` remains true).
    fixture.close_proxy_from_server(t1).await;
    tokio::time::timeout(Duration::from_secs(2), watcher_cleared.notified())
        .await
        .expect("existing watcher did not observe EOF and clear ready");
    assert!(!core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| {
            live.runtime_job.as_ref().is_some_and(|j| !j.is_finished())
        }),
        Some(true),
        "existing watcher must still be unfinished when refresh_composer enters update_live_deferred"
    );

    // Resume `refresh_composer` from its stale pre-EOF `closed = false` snapshot: re-checking
    // `observer.snapshot()` under `state` lock must prevent restoring `ready = true` and must
    // prune the dead client from `chat_clients`.
    snap_proceed.notify_one();
    tokio::time::timeout(Duration::from_secs(2), refresh_task)
        .await
        .expect("refresh_composer did not finish")
        .unwrap();

    // Now allow the existing watcher to exit.
    watcher_exit.notify_one();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if core
            .read_live(&conversation, |live| {
                live.runtime_job.as_ref().is_some_and(|j| j.is_finished())
            })
            .unwrap_or(false)
        {
            break;
        }
        assert!(Instant::now() < deadline, "existing watcher did not exit");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    assert!(
        !core.snapshot().composer.ready,
        "composer.ready must remain false on a closed client after refresh_composer races existing watcher"
    );
    assert!(
        core.chat_clients.lock().await.is_empty(),
        "dead client must be pruned from chat_clients"
    );
    fixture.wait_open_proxies(0).await;
    fixture.stop().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn responding_eof_after_state_snapshot_before_watcher_spawn_delivers_failed_and_clears_ready()
{
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);
    let key = AgentKey::new("pool-host", &agent);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });
    core.update_live(&conversation, |live| {
        live.publish_conversation(
            vec![Arc::new(Item::new(
                "u-1".into(),
                Role::User,
                vec![Block::Text("hello".into())],
            ))],
            true,
        );
    });
    core.refresh_composer(&fixture.connection, &conversation, &agent, 0)
        .await;

    // Drive client into Responding with a streamed assistant delta.
    for event in [
        json!({"method":"turn/started","params":{"threadId":t1,"turn":{"id":"turn-live"}}}),
        json!({"method":"item/started","params":{"threadId":t1,"turnId":"turn-live","item":{"id":"msg-live","type":"agentMessage","phase":"final_answer"}}}),
        json!({"method":"item/agentMessage/delta","params":{"threadId":t1,"turnId":"turn-live","itemId":"msg-live","delta":"Streaming..."}}),
    ] {
        fixture.push_server_event(t1, event).await;
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot.response_activity == ResponseActivity::Responding
            && snapshot
                .conversation
                .iter()
                .any(|m| m.id == "msg-live" && m.text() == "Streaming...")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "streamed delta was not published"
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // Remove the existing watcher so `refresh_composer` must spawn a fresh `watch_client_runtime`
    // using the SAME `observer` whose `borrow_and_update()` ran right before `observer.snapshot()`.
    let client_ref = core
        .chat_clients
        .lock()
        .await
        .get(&key)
        .cloned()
        .expect("client present");
    let test_obs = client_ref.observer();
    let wake = core
        .read_live(&conversation, |live| live.history_wake.clone())
        .unwrap();
    core.update_live(&conversation, |live| {
        if let Some(job) = live.runtime_job.take() {
            job.abort();
        }
        live.runtime_client_id = None;
        live.composer.ready = false;
    });
    let notified = wake.notified();
    tokio::pin!(notified);

    // Pause `refresh_composer` AFTER `observer.borrow_and_update()` + `observer.snapshot()`
    // observes `(Responding, fresh_closed = false)` and BEFORE spawning `watch_client_runtime`.
    let (entered_tx, entered_rx) = tokio::sync::oneshot::channel();
    let (proceed_tx, proceed_rx) = std::sync::mpsc::sync_channel(1);
    *lock(&core.pre_spawn_watcher_hook) = Some(Box::new(move || {
        let _ = entered_tx.send(());
        let _ = proceed_rx.recv();
    }));

    let refresh_task = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), entered_rx)
        .await
        .expect("refresh_composer did not reach pre-spawn hook")
        .unwrap();

    // Server sends EOF and `reader` sets BOTH `ObservedRuntime.closed = true` AND `rx_closed = true`
    // BEFORE `refresh_composer` spawns `watch_client_runtime`.
    fixture.close_proxy_from_server(t1).await;
    let deadline = Instant::now() + Duration::from_secs(2);
    while !(test_obs.snapshot().1 && client_ref.is_closed()) {
        assert!(
            Instant::now() < deadline,
            "reader did not complete EOF teardown before watcher spawn"
        );
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    drop(client_ref);

    // Release `refresh_composer` to spawn `watch_client_runtime` with the pre-EOF `observer`:
    // the spawned watcher must wake immediately, transition Responding -> Failed, clear streamed
    // message, clear `composer.ready = false`, and wake `history_wake`.
    proceed_tx.send(()).unwrap();
    tokio::time::timeout(Duration::from_secs(2), refresh_task)
        .await
        .expect("refresh_composer did not complete")
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), notified)
        .await
        .expect("spawned watcher did not trigger history_wake after pre-spawn EOF");

    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let snapshot = core.snapshot();
        if snapshot.response_activity == ResponseActivity::Failed
            && !snapshot.composer.ready
            && snapshot.conversation.len() == 1
            && snapshot.composer.details.contains("chat connection closed")
        {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "spawned watcher did not deliver terminal Failed + ready=false: activity={:?}, ready={}, len={}, details={:?}",
            snapshot.response_activity,
            snapshot.composer.ready,
            snapshot.conversation.len(),
            snapshot.composer.details
        );
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    fixture.wait_open_proxies(0).await;
    fixture.stop().await;
}

#[tokio::test]
async fn superseded_client_aborts_before_chat_selection_and_never_clobbers_uninitialized_replacement()
 {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let fixture = MultiProxyFixture::start(&[t1]).await;
    let core = &fixture.core;
    let agent = MultiProxyFixture::make_agent(t1);
    let conversation = ConversationKey::new("pool-host", &agent.terminal_id);
    let key = AgentKey::new("pool-host", &agent);
    let draft_key = AgentKey::draft_model(&conversation.host, &conversation.conversation);

    core.select(Some(conversation.clone()), |s| {
        s.selected_host = Some("pool-host".into());
        s.agents = vec![agent.clone()];
    });

    // Seed a draft model selection in `chat-settings` so we can prove stale Client A never calls
    // `chat_selection()` (which removes the draft entry on consumption).
    {
        let store = lock(&core.store);
        let store = store.as_ref().unwrap();
        let mut settings: BTreeMap<AgentKey, Selection> = BTreeMap::new();
        settings.insert(
            draft_key.clone(),
            Selection {
                model: "fixture".into(),
                effort: "high".into(),
                ..Selection::default()
            },
        );
        store.write_document("chat-settings", &settings).unwrap();
    }

    // Pause Client A right after `observe_thread()` finishes, before the post-observe commit lock.
    let a_entered = Arc::new(Notify::new());
    let a_proceed = Arc::new(Notify::new());
    *lock(&core.post_observe_hook) = Some((a_entered.clone(), a_proceed.clone()));
    let task_a = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), a_entered.notified())
        .await
        .expect("client A did not reach post-observe hook");

    // Evict Client A from `chat_clients` and install replacement Client B while B is still gated
    // inside `observe_thread()` — so `live.runtime_client_id` is STILL `None`!
    let held_a = core
        .chat_clients
        .lock()
        .await
        .remove(&key)
        .expect("client A installed");
    let client_a_id = held_a.id();

    let (b_started, b_release) = (Arc::new(Notify::new()), Arc::new(Notify::new()));
    fixture.script_resume(
        t1,
        vec![
            ResumeAction::NoRollout,
            ResumeAction::Gate((b_started.clone(), b_release.clone())),
        ],
    );
    let task_b = {
        let core = core.clone();
        let conn = fixture.connection.clone();
        let conv = conversation.clone();
        let agent = agent.clone();
        tokio::spawn(async move {
            core.refresh_composer(&conn, &conv, &agent, 0).await;
        })
    };
    tokio::time::timeout(Duration::from_secs(2), b_started.notified())
        .await
        .expect("client B did not install and enter observe_thread");
    let client_b_id = core
        .chat_clients
        .lock()
        .await
        .get(&key)
        .expect("client B installed in chat_clients")
        .id();
    assert!(client_b_id > client_a_id);
    assert_eq!(
        core.read_live(&conversation, |live| live.runtime_client_id),
        Some(None),
        "replacement client B has not set runtime_client_id yet"
    );

    // Resume stale Client A: it must see `Arc::ptr_eq` mismatch under `chat_clients` lock and exit
    // cleanly WITHOUT consuming the draft via `chat_selection()` or writing into `live`.
    a_proceed.notify_one();
    tokio::time::timeout(Duration::from_secs(2), task_a)
        .await
        .expect("stale task A did not finish")
        .unwrap();

    assert!(!core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| (
            live.runtime_client_id,
            live.runtime_job.is_some()
        )),
        Some((None, false))
    );
    {
        let store = lock(&core.store);
        let settings: BTreeMap<AgentKey, Selection> = store
            .as_ref()
            .unwrap()
            .read_document("chat-settings")
            .unwrap()
            .unwrap_or_default();
        assert!(
            settings.contains_key(&draft_key),
            "superseded client A must not consume draft settings"
        );
    }

    // Now unblock replacement Client B: B consumes the draft, marks ready, and installs its watcher.
    b_release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), task_b)
        .await
        .expect("replacement task B did not finish")
        .unwrap();
    assert!(core.snapshot().composer.ready);
    assert_eq!(
        core.read_live(&conversation, |live| (
            live.runtime_client_id,
            live.runtime_job.as_ref().is_some_and(|j| !j.is_finished())
        )),
        Some((Some(client_b_id), true))
    );
    {
        let store = lock(&core.store);
        let settings: BTreeMap<AgentKey, Selection> = store
            .as_ref()
            .unwrap()
            .read_document("chat-settings")
            .unwrap()
            .unwrap_or_default();
        assert!(
            !settings.contains_key(&draft_key),
            "replacement client B should consume the preserved draft settings"
        );
        assert!(settings.contains_key(&key));
    }

    drop(held_a);
    fixture.wait_open_proxies(1).await;
    fixture.stop().await;
}

#[tokio::test]
async fn activate_session_uses_returned_record_without_archive_roundtrip_and_connects_verified() {
    use kite_agent::sessions::{Catalog, Record};

    let fixture = Fixture::start("codex").await;
    let core = &fixture.core;
    let id = "a".repeat(32);
    let reference = kite_terminal::api::AgentSession {
        source: "kite:codex".into(),
        agent: "codex".into(),
        kind: "id".into(),
        value: THREAD.into(),
    };
    let mut archived = Record::draft(id.clone(), "codex".into(), "Fast Resume".into(), None, 1);
    archived.archived = true;
    archived.reference = Some(reference.clone());
    let initial_catalog = Catalog {
        revision: 4,
        now_ms: 1,
        sessions: vec![archived.clone()],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&initial_catalog).unwrap();
    core.install_catalog("owned-host", &initial_catalog)
        .unwrap();

    let mut updated = archived.clone();
    updated.archived = false;
    updated.pane_id = "hc:t1".into();
    updated.terminal_id = "hc:t1".into();
    updated.workspace_id = "hc".into();
    let opened_agent = json!({
        "terminal_id": "hc:t1",
        "pane_id": "hc:t1",
        "workspace_id": "hc",
        "tab_id": "hc:t1",
        "agent": "codex",
        "agent_status": "idle",
        "revision": 1,
        "interactive_ready": true,
        "agent_session": reference
    });
    *lock(&fixture.opened) = json!({
        "wire_response": {
            "agent": opened_agent,
            "record": updated,
            "revision": 5
        }
    });
    lock(&fixture.exec_commands).clear();
    core.activate_session(&fixture.connection, &id)
        .await
        .unwrap();

    // Fast path must NOT invoke Repository::archive (catalog-read / catalog-write).
    let cmds = lock(&fixture.exec_commands).clone();
    assert!(
        cmds.iter().any(|c| c.contains("session-open")),
        "expected session-open, got {cmds:?}"
    );
    assert!(
        !cmds
            .iter()
            .any(|c| c.contains("catalog-read") || c.contains("catalog-write")),
        "fast activate_session must skip archive roundtrip, got {cmds:?}"
    );
    let saved = core
        .session_record("owned-host", &id)
        .expect("record updated in session book");
    assert!(!saved.archived);
    assert_eq!(saved.pane_id, "hc:t1");

    // A stale background catalog poll at revision 4 must NOT revert the revision-5 update.
    core.install_catalog("owned-host", &initial_catalog)
        .unwrap();
    assert!(
        !core.session_record("owned-host", &id).unwrap().archived,
        "stale revision 4 catalog must not revert revision 5 opened record"
    );

    // Refreshing composer on an already-connected host must use connect_verified (no api-version).
    let key = ConversationKey::new("owned-host", &id);
    let live_agent: Agent = serde_json::from_value(opened_agent.clone()).unwrap();
    lock(&fixture.exec_commands).clear();
    core.refresh_composer(&fixture.connection, &key, &live_agent, 0)
        .await;
    let composer_cmds = lock(&fixture.exec_commands).clone();
    assert!(
        composer_cmds.iter().any(|c| c.contains("proxy --pane")),
        "expected proxy open, got {composer_cmds:?}"
    );
    assert!(
        !composer_cmds.iter().any(|c| c.ends_with("api-version")),
        "refresh_composer must not repeat api-version, got {composer_cmds:?}"
    );

    // When session-open returns a record absent from the local session book,
    // finish_activated_session refreshes via catalog-read without issuing catalog-write.
    let missing_id = "b".repeat(32);
    let mut remote_rec =
        Record::draft(missing_id.clone(), "codex".into(), "Remote".into(), None, 2);
    remote_rec.archived = false;
    remote_rec.reference = Some(reference.clone());
    remote_rec.pane_id = "hc:t1".into();
    remote_rec.terminal_id = "hc:t1".into();
    remote_rec.workspace_id = "hc".into();
    let remote_catalog = Catalog {
        revision: 6,
        now_ms: 2,
        sessions: vec![updated, remote_rec.clone()],
    };
    *lock(&fixture.catalog) = serde_json::to_value(&remote_catalog).unwrap();
    *lock(&fixture.opened) = json!({
        "wire_response": {
            "agent": opened_agent,
            "record": remote_rec,
            "revision": 6
        }
    });
    lock(&fixture.exec_commands).clear();
    core.activate_session(&fixture.connection, &missing_id)
        .await
        .unwrap();
    let refresh_cmds = lock(&fixture.exec_commands).clone();
    assert!(
        refresh_cmds.iter().any(|c| c.contains("catalog-read")),
        "missing local record must refresh via catalog-read, got {refresh_cmds:?}"
    );
    assert!(
        !refresh_cmds.iter().any(|c| c.contains("catalog-write")),
        "refreshing an opened session must not rewrite catalog, got {refresh_cmds:?}"
    );
    assert!(
        !core
            .session_record("owned-host", &missing_id)
            .unwrap()
            .archived
    );

    fixture.stop().await;
}

#[tokio::test]
async fn create_session_uses_session_create_open_and_preserves_failure_draft_ux() {
    let fixture = Fixture::start("codex").await;
    let core = fixture.core.clone();
    let codex_provider = providers::Provider {
        id: "codex".into(),
        managed_chat: true,
        models: true,
        attachments: true,
        skills: false,
        usage: false,
        pause: false,
        terminal: false,
        release: true,
    };
    *lock(&fixture.providers) = vec![codex_provider.clone()];
    core.update(|s| {
        s.selected_host = Some("owned-host".into());
        s.providers = vec![codex_provider];
    });
    let reference = kite_terminal::api::AgentSession {
        source: "kite:codex".into(),
        agent: "codex".into(),
        kind: "id".into(),
        value: THREAD.into(),
    };
    let fast_agent = json!({
        "terminal_id": "hc:t-fast",
        "pane_id": "hc:t-fast",
        "workspace_id": "hc",
        "tab_id": "hc:t-fast",
        "agent": "codex",
        "agent_status": "idle",
        "revision": 1,
        "interactive_ready": true,
        "agent_session": reference
    });

    // 1. Single SSH exec `session-create-open` creates and opens the session.
    let fast_connection = Arc::new(Connected {
        machine: fixture.connection.machine.clone(),
        generation: fixture.connection.generation,
        host: fixture.connection.host.clone(),
        ssh: fixture.connection.ssh.clone(),
        terminal: TerminalClient::None,
        version: fixture.connection.version.clone(),
        path: fixture.connection.path.clone(),
        capability: fixture.connection.capability.clone(),
        provider_scan: Mutex::new(ProviderScanState::default()),
    });
    *lock(&core.connected) = Some(fast_connection);
    *lock(&fixture.opened) = json!({ "agent": fast_agent });
    lock(&fixture.exec_commands).clear();

    let created_id = core
        .create_session_with_handoff(
            "codex".into(),
            "/tmp".into(),
            "Fast Create".into(),
            None,
            true,
        )
        .await
        .unwrap();
    let cmds = lock(&fixture.exec_commands).clone();
    assert!(
        cmds.iter().any(|c| c.contains("session-create-open")),
        "expected session-create-open, got {cmds:?}"
    );
    assert!(
        !cmds.iter().any(|c| {
            c.contains("catalog-read") || c.contains("catalog-write") || c.contains("session-open")
        }),
        "create_session must avoid 3-step catalog/open roundtrips, got {cmds:?}"
    );
    let saved = core
        .session_record("owned-host", &created_id)
        .expect("newly created record installed in session book");
    assert_eq!(saved.title, "Fast Create");
    assert_eq!(saved.pane_id, "hc:t-fast");
    assert_eq!(
        core.snapshot().selected_session.as_deref(),
        Some(created_id.as_str())
    );

    // 2. If session-create-open fails after persisting draft, draft is selected with AgentStart failure.
    *lock(&fixture.opened) = json!({ "fail_message": "codex launch timed out" });
    lock(&fixture.exec_commands).clear();
    let err = core
        .create_session_with_handoff(
            "codex".into(),
            "/tmp".into(),
            "Failed Open".into(),
            None,
            true,
        )
        .await
        .unwrap_err();
    assert!(err.to_string().contains("codex launch timed out"));
    let snapshot = core.snapshot();
    assert_eq!(
        snapshot.failure.as_ref().map(|f| f.code),
        Some(FailureCode::AgentStart)
    );
    let failed_id = snapshot
        .selected_session
        .expect("failed draft session must be selected");
    assert_eq!(
        core.session_record("owned-host", &failed_id)
            .expect("draft record installed from fallback catalog read")
            .title,
        "Failed Open"
    );

    fixture.stop().await;
}

#[tokio::test]
async fn archiving_working_sessions_reclaims_chat_clients_and_frees_persistent_pool_slots() {
    let t1 = "11111111-1111-1111-1111-111111111111";
    let t2 = "22222222-2222-2222-2222-222222222222";
    let t3 = "33333333-3333-3333-3333-333333333333";
    let t4 = "44444444-4444-4444-4444-444444444444";
    let t5 = "55555555-5555-5555-5555-555555555555";
    let fixture = MultiProxyFixture::start(&[t1, t2, t3, t4, t5]).await;
    let core = &fixture.core;
    let agents = [
        MultiProxyFixture::make_agent(t1),
        MultiProxyFixture::make_agent(t2),
        MultiProxyFixture::make_agent(t3),
        MultiProxyFixture::make_agent(t4),
        MultiProxyFixture::make_agent(t5),
    ];
    core.update(|s| {
        s.selected_host = Some("pool-host".into());
        s.agents = agents.to_vec();
    });
    core.sync_sessions(
        &fixture.connection,
        &agents,
        0,
        &mut CatalogCache::default(),
    )
    .await
    .unwrap();
    let sessions = core.snapshot().sessions;
    let session_id_for = |agent: &Agent| {
        sessions
            .iter()
            .find(|s| s.agent_id.as_deref() == Some(agent.terminal_id.as_str()))
            .expect("synced session")
            .id
            .clone()
    };
    let sids: Vec<String> = agents.iter().map(session_id_for).collect();

    // Connect 4 active working chat clients to saturate MAX_CHAT_CLIENTS (4).
    for (idx, thread) in [t1, t2, t3, t4].iter().enumerate() {
        let conv = ConversationKey::new("pool-host", &sids[idx]);
        core.select(Some(conv.clone()), |_| {});
        core.refresh_composer(&fixture.connection, &conv, &agents[idx], 0)
            .await;
        fixture
            .push_server_event(
                thread,
                json!({"method":"turn/started","params":{"threadId":thread,"turn":{"id":format!("turn-{idx}")}}}),
            )
            .await;
        let key = AgentKey::new("pool-host", &agents[idx]);
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let protected = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .is_some_and(|c| c.has_protected_activity());
            if protected {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "client {idx} never entered protected turn"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
    assert_eq!(core.chat_clients.lock().await.len(), 4);

    // Verify `chat_client_protected` refuses to protect archived-only active clients.
    {
        let clients = core.chat_clients.lock().await;
        let k0 = AgentKey::new("pool-host", &agents[0]);
        let c0 = clients.get(&k0).unwrap();
        assert!(AppCore::chat_client_protected(c0, &k0, None, None, false));
        assert!(!AppCore::chat_client_protected(c0, &k0, None, None, true));
    }

    // Archive all 4 working sessions: every ChatClient & SSH proxy slot must be reclaimed.
    for sid in &sids[..4] {
        core.archive_session(sid.clone(), true).await.unwrap();
    }
    assert!(
        core.chat_clients.lock().await.is_empty(),
        "archiving active sessions must reclaim their ChatClients"
    );
    fixture.wait_open_proxies(0).await;

    // Opening the 5th session must connect cleanly without hitting CHAT_CLIENT_CAPACITY_ERROR.
    let conv5 = ConversationKey::new("pool-host", &sids[4]);
    core.select(Some(conv5.clone()), |_| {});
    core.refresh_composer(&fixture.connection, &conv5, &agents[4], 0)
        .await;
    assert_eq!(core.chat_clients.lock().await.len(), 1);
    assert!(
        core.read_live(&conv5, |live| live.composer.ready) == Some(true),
        "5th session composer must connect cleanly after archiving 4 working sessions"
    );

    fixture.stop().await;
}
