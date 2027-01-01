//! Codex app-server v2 over an authenticated SSH exec channel. One host owner per pane.
use crate::Block;
use crate::interaction::{Answer, RuntimeState};
use crate::usage::{self, AccountUsage};
use kite_ssh::Session;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::{
    io::{
        AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt,
        BufReader,
    },
    sync::{Mutex as AsyncMutex, oneshot, watch},
    task::JoinHandle,
};

pub mod envelope;
pub mod settings;
pub mod skills;
pub use settings::SessionSetting;
use skills::{Skill, SkillDraft};

const DEADLINE: Duration = Duration::from_secs(25);
const MAX_LINE: usize = 2 * 1024 * 1024;
pub const MAX_FILE: u64 = 25 * 1024 * 1024;
const MAX_THUMBNAIL: u64 = 96 * 1024;
pub const BACKEND_PROTOCOL: u64 = 10;
pub const BACKEND_SOURCE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/host.js"));
pub const SPEED_SETTING: &str = "service_tier";
const STANDARD_SPEED: &str = "default";

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Ssh(#[from] kite_ssh::SshError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("chat backend: {0}")]
    Remote(String),
    #[error(
        "Chat request timed out; delivery may have occurred, inspect the conversation before resubmitting"
    )]
    Timeout,
    #[error("invalid composer input: {0}")]
    Invalid(&'static str),
    #[error("session catalog revision conflict")]
    Conflict,
    #[error("host node unavailable: {0}")]
    NodeUnavailable(&'static str),
}
fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}
pub fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}
pub fn helper_command(args: &str) -> String {
    format!("\"$HOME/.local/bin/kite-node\" backend {args}")
}

fn decode_compressed_json(bytes: &[u8], limit: usize) -> Result<Vec<u8>, Error> {
    use std::io::Read;
    if bytes.len() > limit || !bytes.starts_with(&[0x1f, 0x8b]) {
        return Err(Error::Invalid("host JSON response"));
    }
    let mut data = Vec::new();
    flate2::read::GzDecoder::new(bytes)
        .take(limit as u64 + 1)
        .read_to_end(&mut data)?;
    if data.len() > limit {
        return Err(Error::Invalid("host JSON response too large"));
    }
    Ok(data)
}

/// Execute a host JSON command that natively returns gzip-compressed JSON.
pub async fn read_compressed_json(
    ssh: &Session,
    command: &str,
    limit: usize,
) -> Result<Vec<u8>, Error> {
    let output = ssh.exec(command, &[]).await?;
    if output.exit_status != Some(0) {
        return Err(Error::Invalid("host JSON response"));
    }
    decode_compressed_json(&output.stdout, limit)
}

/// Require the matching live host node; the desktop installation owns the adapter.
pub async fn require_node(ssh: &Session) -> Result<Value, Error> {
    let output = ssh
        .exec("\"$HOME/.local/bin/kite-node\" api-version", &[])
        .await?;
    if output.exit_status != Some(0) {
        return Err(Error::NodeUnavailable(
            "enable the Kite desktop host service on the target machine",
        ));
    }
    let info: Value = serde_json::from_slice(&output.stdout)?;
    if info["api"] != 1 || info["backendProtocol"] != BACKEND_PROTOCOL || info["harnessApi"] != 2 {
        return Err(Error::NodeUnavailable("host node protocol mismatch"));
    }
    Ok(info)
}

pub async fn launch_args(
    ssh: &Session,
    pane: &str,
    terminal_path: &str,
) -> Result<Vec<String>, Error> {
    let out = ssh
        .exec(
            &helper_command(&format!(
                "ensure --pane {} --terminal-path {}",
                quote(pane),
                quote(terminal_path)
            )),
            &[],
        )
        .await?;
    if out.exit_status != Some(0) {
        return Err(Error::Remote(
            String::from_utf8_lossy(&out.stderr)
                .chars()
                .take(1024)
                .collect(),
        ));
    }
    let v: Value = serde_json::from_slice(&out.stdout)?;
    let socket = v["socket"]
        .as_str()
        .filter(|s| s.starts_with('/') && !s.chars().any(char::is_control))
        .ok_or(Error::Invalid("backend socket"))?;
    Ok(vec![
        "--remote".into(),
        format!("unix://{socket}"),
        "-c".into(),
        "check_for_update_on_startup=false".into(),
    ])
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Effort {
    pub reasoning_effort: String,
    pub description: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct ServiceTier {
    pub id: String,
    pub name: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    pub model: String,
    pub display_name: String,
    pub description: String,
    pub hidden: bool,
    pub is_default: bool,
    pub default_reasoning_effort: String,
    pub supported_reasoning_efforts: Vec<Effort>,
    pub input_modalities: Vec<String>,
    #[serde(default)]
    pub service_tiers: Vec<ServiceTier>,
    pub default_service_tier: Option<String>,
}
impl Model {
    fn service_tier(&self, id: &str) -> Option<&str> {
        if id == STANDARD_SPEED {
            return Some(STANDARD_SPEED);
        }
        self.service_tiers
            .iter()
            .find(|tier| tier.id == id || (id == "fast" && tier.id == "priority"))
            .map(|tier| tier.id.as_str())
    }
}
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
pub struct Selection {
    pub model: String,
    pub effort: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub service_tier: Option<String>,
    /// Explicit permission overrides sent with a turn.
    #[serde(default)]
    pub settings: BTreeMap<String, String>,
}
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct Attachment {
    pub id: String,
    pub name: String,
    pub mime: String,
    pub size: u64,
    pub path: String,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Upload {
    pub attachment: Attachment,
    pub sent: u64,
    pub failed: bool,
    pub local_path: String,
}
#[derive(Clone, Debug, Default)]
pub struct Composer {
    pub ready: bool,
    pub loading: bool,
    pub details: String,
    pub failure_item_id: Option<String>,
    pub models: Vec<Model>,
    pub selection: Selection,
    pub settings: Vec<SessionSetting>,
    pub uploads: Vec<Upload>,
    pub usage: AccountUsage,
    pub skills: SkillDraft,
}

type Replies = Arc<Mutex<BTreeMap<String, oneshot::Sender<Result<Value, String>>>>>;
type BoxWriter = Box<dyn AsyncWrite + Send + Unpin>;
struct Rpc {
    writer: Arc<AsyncMutex<Option<BoxWriter>>>,
    replies: Replies,
    sequence: AtomicU64,
    closed: Arc<AtomicBool>,
    shutdown: watch::Sender<bool>,
    deadline: Duration,
}
static CLIENT_IDS: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
struct ObservedRuntime {
    state: RuntimeState,
    closed: bool,
}

impl ObservedRuntime {
    fn revisions(&self) -> (u64, u64, bool) {
        (
            self.state.stream_revision(),
            self.state.history_revision(),
            self.closed,
        )
    }
}

fn publish_revisions(updates: &watch::Sender<(u64, u64, bool)>, revisions: (u64, u64, bool)) {
    updates.send_if_modified(|current| {
        if *current != revisions {
            *current = revisions;
            true
        } else {
            false
        }
    });
}

/// Hard terminal write barrier: once `ObservedRuntime.closed` is set on EOF,
/// no in-flight RPC or late reader frame may mutate `RuntimeState` or overwrite
/// `updates` revisions.
fn mutate_observed_if_open(
    runtime: &Mutex<ObservedRuntime>,
    updates: &watch::Sender<(u64, u64, bool)>,
    f: impl FnOnce(&mut RuntimeState),
) -> bool {
    let mut observed = lock(runtime);
    if observed.closed {
        return false;
    }
    f(&mut observed.state);
    publish_revisions(updates, observed.revisions());
    true
}

fn close_observed_on_eof(
    runtime: &Mutex<ObservedRuntime>,
    updates: &watch::Sender<(u64, u64, bool)>,
) {
    let mut observed = lock(runtime);
    if observed.closed {
        return;
    }
    if !matches!(
        observed.state.phase(),
        crate::interaction::Activity::Idle | crate::interaction::Activity::Failed
    ) {
        observed.state.disconnected();
    } else {
        observed.state.clear_pending_interactions();
    }
    observed.closed = true;
    publish_revisions(updates, observed.revisions());
}

async fn wait_shutdown(rx: &mut watch::Receiver<bool>) {
    let _ = rx.wait_for(|closed| *closed).await;
}

struct ReplyGuard<'a> {
    replies: &'a Replies,
    id: Option<String>,
}

impl Drop for ReplyGuard<'_> {
    fn drop(&mut self) {
        if let Some(id) = self.id.take() {
            lock(self.replies).remove(&id);
        }
    }
}

struct WriteGuard<'a> {
    rpc: &'a Rpc,
    guard: tokio::sync::MutexGuard<'a, Option<BoxWriter>>,
    writer: Option<BoxWriter>,
}

impl WriteGuard<'_> {
    fn restore(mut self) {
        if let Some(writer) = self.writer.take() {
            *self.guard = Some(writer);
        }
    }
}

impl Drop for WriteGuard<'_> {
    fn drop(&mut self) {
        if let Some(writer) = self.writer.take() {
            // Cancelled, timed out, or errored mid-write: discard the writer
            // so buffered ChannelTx state is never reused, and wake the reader
            // task to publish disconnect state and drop ReadHalf.
            drop(writer);
            self.rpc.trigger_shutdown();
        }
    }
}

/// Lightweight observer of a [`Client`]'s runtime state and revision updates.
/// Holds no `Rpc`, `ByteStream`, or reader handle, so retaining it cannot keep
/// the underlying SSH channel open, yet it still delivers an atomic
/// `(RuntimeState, closed)` snapshot even after the last `Arc<Client>` has
/// been pruned and dropped.
pub struct ClientObserver {
    id: u64,
    runtime: Arc<Mutex<ObservedRuntime>>,
    updates: watch::Receiver<(u64, u64, bool)>,
}

impl ClientObserver {
    pub fn id(&self) -> u64 {
        self.id
    }
    pub fn phase(&self) -> crate::interaction::Activity {
        lock(&self.runtime).state.phase()
    }
    /// Atomically reads `(RuntimeState, closed)` under the same mutex so
    /// observers never witness a torn `(Responding, closed = true)` transition.
    pub fn snapshot(&self) -> (RuntimeState, bool) {
        let observed = lock(&self.runtime);
        (observed.state.clone(), observed.closed)
    }
    pub fn revisions(&self) -> (u64, u64, bool) {
        *self.updates.borrow()
    }
    pub fn borrow_and_update(&mut self) -> (u64, u64, bool) {
        *self.updates.borrow_and_update()
    }
    pub async fn changed(&mut self) -> bool {
        self.updates.changed().await.is_ok()
    }
    pub async fn wait_for_history_or_close(&mut self, last_history: u64) {
        let _ = self
            .updates
            .wait_for(|(_, history_rev, closed)| *closed || *history_rev != last_history)
            .await;
    }
}

pub struct Client {
    id: u64,
    rpc: Arc<Rpc>,
    reader: JoinHandle<()>,
    runtime: Arc<Mutex<ObservedRuntime>>,
    updates: watch::Sender<(u64, u64, bool)>,
    usage: Arc<Mutex<usage::Tracker>>,
    usage_job: Mutex<Option<JoinHandle<()>>>,
    subscribed: AtomicBool,
    #[cfg(test)]
    observe_resume_hook: Mutex<Option<(Arc<tokio::sync::Notify>, Arc<tokio::sync::Notify>)>>,
    pub thread: String,
    pub models: Vec<Model>,
    pub initial: Selection,
    settings: Mutex<Vec<SessionSetting>>,
    settings_refresh: AsyncMutex<()>,
    managed_settings: bool,
    configuration: Value,
    session_service_tier: Option<String>,
}
impl Rpc {
    fn is_disconnected(&self) -> bool {
        self.closed.load(Ordering::SeqCst) || *self.shutdown.borrow()
    }
    fn trigger_shutdown(&self) {
        let _ = self.shutdown.send(true);
    }
    async fn write(&self, value: Value) -> Result<(), Error> {
        if self.is_disconnected() {
            return Err(Error::Remote("backend disconnected".into()));
        }
        let mut bytes = serde_json::to_vec(&value)?;
        if bytes.len() > MAX_LINE {
            return Err(Error::Invalid("request too large"));
        }
        bytes.push(b'\n');
        let mut shutdown_rx = self.shutdown.subscribe();
        let outcome = tokio::time::timeout(self.deadline, async {
            let mut guard = tokio::select! {
                biased;
                _ = wait_shutdown(&mut shutdown_rx) => {
                    return Err(Error::Remote("backend disconnected".into()));
                }
                guard = self.writer.lock() => guard,
            };
            if self.is_disconnected() {
                drop(guard.take());
                return Err(Error::Remote("backend disconnected".into()));
            }
            let Some(writer) = guard.take() else {
                return Err(Error::Remote("backend disconnected".into()));
            };
            let mut active = WriteGuard {
                rpc: self,
                guard,
                writer: Some(writer),
            };
            let io_result = tokio::select! {
                biased;
                _ = wait_shutdown(&mut shutdown_rx) => {
                    return Err(Error::Remote("backend disconnected".into()));
                }
                res = async {
                    let w = active.writer.as_mut().expect("writer taken");
                    w.write_all(&bytes).await?;
                    w.flush().await
                } => res,
            };
            match io_result {
                Ok(()) => {
                    active.restore();
                    Ok(())
                }
                Err(err) => Err(Error::Io(err)),
            }
        })
        .await;
        match outcome {
            Ok(result) => result,
            Err(_) => {
                self.trigger_shutdown();
                Err(Error::Timeout)
            }
        }
    }
    pub async fn request(&self, method: &str, params: Value) -> Result<Value, Error> {
        if self.is_disconnected() {
            return Err(Error::Remote("backend disconnected".into()));
        }
        let id = format!("kite-{}", self.sequence.fetch_add(1, Ordering::Relaxed));
        let (tx, rx) = oneshot::channel();
        lock(&self.replies).insert(id.clone(), tx);
        let _reply_guard = ReplyGuard {
            replies: &self.replies,
            id: Some(id.clone()),
        };
        self.write(json!({"id":id,"method":method,"params":params}))
            .await?;
        let response = tokio::time::timeout(self.deadline, rx).await;
        response
            .map_err(|_| Error::Timeout)?
            .map_err(|_| Error::Remote("backend disconnected".into()))?
            .map_err(Error::Remote)
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        self.reader.abort();
        if let Some(job) = lock(&self.usage_job).take() {
            job.abort();
        }
        self.rpc.trigger_shutdown();
    }
}

impl Client {
    pub async fn connect(ssh: &Session, pane: &str, thread: &str) -> Result<Self, Error> {
        require_node(ssh).await?;
        Self::connect_verified(ssh, pane, thread).await
    }

    /// Connect to a pane proxy on an SSH session whose `kite-node` API version has
    /// already been verified (e.g. during `AppCore::connect`).
    pub async fn connect_verified(ssh: &Session, pane: &str, thread: &str) -> Result<Self, Error> {
        if thread.len() != 36 || !thread.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') {
            return Err(Error::Invalid("thread ID"));
        }
        let stream = ssh
            .open_persistent_command(&helper_command(&format!("proxy --pane {}", quote(pane))))
            .await?;
        Self::from_stream(stream, thread).await
    }

    async fn from_stream<S>(stream: S, thread: &str) -> Result<Self, Error>
    where
        S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
    {
        Self::from_stream_with_deadline(stream, thread, DEADLINE).await
    }

    async fn from_stream_with_deadline<S>(
        stream: S,
        thread: &str,
        deadline: Duration,
    ) -> Result<Self, Error>
    where
        S: AsyncRead + AsyncWrite + Send + Unpin + 'static,
    {
        let (reader, writer) = tokio::io::split(stream);
        let writer: Arc<AsyncMutex<Option<BoxWriter>>> =
            Arc::new(AsyncMutex::new(Some(Box::new(writer))));
        let replies: Replies = Arc::new(Mutex::new(BTreeMap::new()));
        let closed = Arc::new(AtomicBool::new(false));
        let (shutdown, _) = watch::channel(false);
        let runtime = Arc::new(Mutex::new(ObservedRuntime::default()));
        let (updates, _) = watch::channel((0, 0, false));
        let usage = Arc::new(Mutex::new(usage::Tracker::default()));
        let rx_usage = usage.clone();
        let rx_updates = updates.clone();
        let rx_writer = writer.clone();
        let rx_shutdown = shutdown.clone();
        let (rx_replies, rx_closed, rx_runtime, rx_thread) = (
            replies.clone(),
            closed.clone(),
            runtime.clone(),
            thread.to_owned(),
        );
        let reader = tokio::spawn(async move {
            let mut shutdown_rx = rx_shutdown.subscribe();
            let mut reader = BufReader::new(reader);
            loop {
                if *shutdown_rx.borrow() {
                    break;
                }
                let value = tokio::select! {
                    biased;
                    _ = wait_shutdown(&mut shutdown_rx) => break,
                    res = read_json(&mut reader) => match res {
                        Ok(value) => value,
                        Err(_) => break,
                    }
                };
                mutate_observed_if_open(&rx_runtime, &rx_updates, |state| {
                    state.ingest(&value, &rx_thread);
                });
                lock(&rx_usage).ingest(&value, usage::now_ms());
                if value.get("method").is_none()
                    && let Some(id) = value["id"].as_str()
                    && let Some(reply) = lock(&rx_replies).remove(id)
                {
                    let result = value
                        .get("result")
                        .cloned()
                        .ok_or_else(|| value["error"].to_string());
                    let _ = reply.send(result);
                }
            }
            // Abort any blocked writer first so teardown cannot stall behind backpressure.
            let _ = rx_shutdown.send(true);
            // Atomically publish final disconnect state, mark `closed = true` as a hard
            // terminal write barrier, and update `rx_updates` under the same mutex before
            // flipping `rx_closed`, so observers never witness torn state or late resurrection.
            close_observed_on_eof(&rx_runtime, &rx_updates);
            for (_, reply) in std::mem::take(&mut *lock(&rx_replies)) {
                let _ = reply.send(Err("backend channel closed".into()));
            }
            rx_closed.store(true, Ordering::SeqCst);
            // Drop both split halves inside the Tokio task so the underlying
            // ByteStream (and its SSH channel/permit) closes immediately even
            // while an Arc<Client> is still retained by callers.
            drop(reader);
            drop(rx_writer.lock().await.take());
        });
        let mut client = Self {
            id: CLIENT_IDS.fetch_add(1, Ordering::Relaxed),
            rpc: Arc::new(Rpc {
                writer,
                replies,
                sequence: AtomicU64::new(1),
                closed,
                shutdown,
                deadline,
            }),
            reader,
            runtime,
            updates,
            usage,
            usage_job: Mutex::new(None),
            subscribed: AtomicBool::new(false),
            #[cfg(test)]
            observe_resume_hook: Mutex::new(None),
            thread: thread.into(),
            models: vec![],
            initial: Selection::default(),
            settings: Mutex::new(Vec::new()),
            settings_refresh: AsyncMutex::new(()),
            managed_settings: false,
            configuration: Value::Null,
            session_service_tier: None,
        };
        let init = client
            .request(
                "initialize",
                json!({"clientInfo":{"name":"kite","title":"Kite","version":"0.2.0"},"capabilities":{"experimentalApi":true}}),
            )
            .await?;
        client.write(json!({"method":"initialized"})).await?;
        // These reads use distinct RPC IDs and have no data dependencies. Keep
        // thread/resume behind the owner check even on a high-latency SSH link.
        // Codex app-server returns `userAgent` without `serverInfo` and exposes
        // settings via `configRequirements/read`, so prefetch it in the same wave;
        // Kite harnesses return `serverInfo` and inline `session_settings`.
        let prefetch_requirements = init.get("serverInfo").is_none_or(Value::is_null);
        let requirements_req = async {
            if prefetch_requirements {
                Ok::<_, Error>(
                    client
                        .request("configRequirements/read", json!({}))
                        .await
                        .ok(),
                )
            } else {
                Ok(None)
            }
        };
        let (models, loaded, configuration, prefetched_requirements) = tokio::try_join!(
            client.list_models(),
            client.request("thread/loaded/list", json!({})),
            client.request("config/read", json!({"includeLayers":false})),
            requirements_req,
        )?;
        client.models = models;
        if !loaded["data"]
            .as_array()
            .is_some_and(|ids| ids.iter().any(|id| id == thread))
        {
            return Err(Error::Invalid("pane thread is not loaded in its owner"));
        }
        client.initial = Selection {
            model: configuration["config"]["model"]
                .as_str()
                .unwrap_or_default()
                .into(),
            effort: configuration["config"]["model_reasoning_effort"]
                .as_str()
                .unwrap_or_default()
                .into(),
            ..Selection::default()
        };
        client.configuration = configuration["config"].clone();
        let settings = if let Some(settings) = configuration["config"].get("session_settings") {
            client.managed_settings = true;
            settings::decode_native(settings)?
        } else if let Some(requirements) = prefetched_requirements {
            settings::codex(&client.configuration, &requirements["requirements"])
        } else if !prefetch_requirements
            && let Ok(requirements) = client.request("configRequirements/read", json!({})).await
        {
            settings::codex(&client.configuration, &requirements["requirements"])
        } else {
            Vec::new()
        };
        *lock(&client.settings) = settings;
        client.initial = selection(&client.models, &client.initial)?;
        let resumed = client.observe_thread().await?;
        client.session_service_tier = resumed
            .as_ref()
            .and_then(|result| result.get("serviceTier"))
            .unwrap_or(&client.configuration["service_tier"])
            .as_str()
            .map(str::to_owned);
        Ok(client)
    }
    async fn list_models(&self) -> Result<Vec<Model>, Error> {
        let mut result = Vec::new();
        let mut cursor: Option<String> = None;
        for _ in 0..8 {
            let page = self
                .request(
                    "model/list",
                    json!({"limit":100,"cursor":cursor,"includeHidden":false}),
                )
                .await?;
            let models: Vec<Model> = serde_json::from_value(page["data"].clone())?;
            result.extend(models.into_iter().filter(|m| !m.hidden));
            cursor = page["nextCursor"].as_str().map(str::to_owned);
            if cursor.is_none() {
                break;
            }
        }
        Ok(result)
    }

    fn speed_setting(&self, selected: &Selection) -> Option<SessionSetting> {
        let model = self.models.iter().find(|m| m.model == selected.model)?;
        let mut options = vec![settings::SettingChoice {
            value: STANDARD_SPEED.into(),
            name: "Standard".into(),
        }];
        options.extend(
            model
                .service_tiers
                .iter()
                .filter(|tier| !tier.id.is_empty() && tier.id != STANDARD_SPEED)
                .map(|tier| settings::SettingChoice {
                    value: tier.id.clone(),
                    name: tier.name.clone(),
                }),
        );
        if options.len() == 1 {
            return None;
        }
        let current_value = selected
            .service_tier
            .as_deref()
            .or(self.session_service_tier.as_deref())
            .or(model.default_service_tier.as_deref())
            .and_then(|tier| model.service_tier(tier))
            .unwrap_or(STANDARD_SPEED);
        Some(SessionSetting {
            id: SPEED_SETTING.into(),
            name: "Speed".into(),
            current_value: current_value.into(),
            options,
        })
    }
    pub fn displayed_settings(&self, selected: &Selection) -> Vec<SessionSetting> {
        let mut settings = settings::display(&lock(&self.settings), &selected.settings);
        settings.extend(self.speed_setting(selected));
        settings
    }
    pub fn session_settings(&self) -> Vec<SessionSetting> {
        lock(&self.settings).clone()
    }
    fn record_thread_approval(&self, resumed: &Value) {
        // config/read describes the Codex owner defaults. thread/resume reports
        // the approval policy currently applied to this specific thread.
        if !self.managed_settings
            && let Some(policy) = resumed["approvalPolicy"].as_str()
            && let Some(setting) = lock(&self.settings).iter_mut().find(|setting| {
                setting.id == "approval_policy" && setting.options.iter().any(|o| o.value == policy)
            })
        {
            setting.current_value = policy.into();
        }
    }
    pub async fn refresh_session_settings(&self) -> Result<(), Error> {
        let _refresh = self.settings_refresh.lock().await;
        if self.managed_settings {
            let response = self
                .request("config/read", json!({"includeLayers":false}))
                .await?;
            let settings = settings::decode_native(&response["config"]["session_settings"])?;
            *lock(&self.settings) = settings;
        } else {
            self.record_thread_approval(&self.resume_thread().await?);
        }
        Ok(())
    }
    pub fn select_speed(&self, selected: &mut Selection, value: String) -> Result<(), Error> {
        let mut proposed = selection(&self.models, selected)?;
        if !self
            .speed_setting(&proposed)
            .is_some_and(|setting| setting.options.iter().any(|option| option.value == value))
        {
            return Err(Error::Invalid("model speed unavailable"));
        }
        proposed.service_tier = Some(value);
        *selected = proposed;
        Ok(())
    }
    pub fn id(&self) -> u64 {
        self.id
    }
    pub fn phase(&self) -> crate::interaction::Activity {
        lock(&self.runtime).state.phase()
    }
    pub fn has_protected_activity(&self) -> bool {
        lock(&self.runtime).state.has_protected_activity()
    }
    pub fn runtime(&self) -> RuntimeState {
        lock(&self.runtime).state.clone()
    }
    pub fn subscribe(&self) -> watch::Receiver<(u64, u64, bool)> {
        self.updates.subscribe()
    }
    pub fn observer(&self) -> ClientObserver {
        ClientObserver {
            id: self.id,
            runtime: self.runtime.clone(),
            updates: self.updates.subscribe(),
        }
    }
    fn mutate_runtime_if_open(&self, f: impl FnOnce(&mut RuntimeState)) -> bool {
        mutate_observed_if_open(&self.runtime, &self.updates, f)
    }
    pub fn usage(&self) -> AccountUsage {
        lock(&self.usage).snapshot(usage::now_ms())
    }
    pub fn refresh_usage(&self, force: bool) {
        let mut job = lock(&self.usage_job);
        if job.as_ref().is_some_and(|task| !task.is_finished()) {
            return;
        }
        let Some(refresh) = lock(&self.usage).begin(force, std::time::Instant::now()) else {
            return;
        };
        let rpc = self.rpc.clone();
        let usage = self.usage.clone();
        // The worker owns only the request transport, never the Client itself.
        // Dropping the Client can immediately cancel it alongside the reader.
        *job = Some(tokio::spawn(async move {
            let result = async {
                let account = rpc
                    .request("account/read", json!({"refreshToken":false}))
                    .await
                    .map_err(|_| "account read failed")?;
                let limits = if matches!(
                    account["account"]["type"].as_str(),
                    Some("chatgpt" | "antigravity")
                ) {
                    Some(
                        rpc.request("account/rateLimits/read", json!({}))
                            .await
                            .map_err(|_| "quota read failed")?,
                    )
                } else {
                    None
                };
                usage::decode(&account, limits.as_ref(), usage::now_ms())
            }
            .await;
            lock(&usage).finish(refresh, result);
        }));
    }
    pub fn reconcile_async(&self, history: &crate::async_input::History) {
        self.mutate_runtime_if_open(|state| state.reconcile_async(history));
    }
    pub fn is_observing(&self) -> bool {
        self.subscribed.load(Ordering::SeqCst)
    }
    async fn resume_thread(&self) -> Result<Value, Error> {
        let resumed = self
            .request(
                "thread/resume",
                json!({"threadId":self.thread,"excludeTurns":true}),
            )
            .await?;
        if resumed["thread"]["id"] != self.thread {
            return Err(Error::Invalid("resumed thread mismatch"));
        }
        Ok(resumed)
    }
    pub async fn observe_thread(&self) -> Result<Option<Value>, Error> {
        if self.subscribed.load(Ordering::SeqCst) {
            return Ok(None);
        }
        match self.resume_thread().await {
            Ok(value) => {
                #[cfg(test)]
                {
                    let hook = lock(&self.observe_resume_hook).take();
                    if let Some((entered, proceed)) = hook {
                        entered.notify_one();
                        proceed.notified().await;
                    }
                }
                let mut turn_revision = None;
                let open = self.mutate_runtime_if_open(|state| {
                    if value["thread"].get("status").is_some() {
                        state.ingest(
                            &json!({"method":"thread/status/changed","params":{"threadId":self.thread,"status":value["thread"]["status"]}}),
                            &self.thread,
                        );
                    }
                    if value["thread"]["status"]["type"] == "idle" {
                        turn_revision = Some(state.turn_revision());
                    }
                });
                if !open {
                    return Err(Error::Remote("backend disconnected".into()));
                }
                self.record_thread_approval(&value);
                self.subscribed.store(true, Ordering::SeqCst);
                if let Some(revision) = turn_revision
                    && let Ok(page) = self
                        .request(
                            "thread/turns/list",
                            json!({"threadId":self.thread,"limit":1,"itemsView":"notLoaded","sortDirection":"desc"}),
                        )
                        .await
                    && let Some(turn) = page["data"].as_array().and_then(|turns| turns.first())
                {
                    self.mutate_runtime_if_open(|state| state.restore_failed_turn(revision, turn));
                }
                Ok(Some(value))
            }
            Err(Error::Remote(details)) if details.contains("no rollout found for thread id") => {
                Ok(None)
            }
            Err(error) => Err(error),
        }
    }
    pub async fn answer(&self, id: &str, answers: &[Answer]) -> Result<(), Error> {
        self.answer_with_params(id, answers, None).await
    }
    pub async fn answer_with_params(
        &self,
        id: &str,
        answers: &[Answer],
        standalone: Option<Value>,
    ) -> Result<(), Error> {
        let follow_up = {
            let observed = lock(&self.runtime);
            if observed.closed {
                return Err(Error::Remote("backend disconnected".into()));
            }
            observed.state.async_reply(id, answers)?
        };
        if let Some(text) = follow_up {
            let turns = self.request("thread/turns/list", json!({"threadId":self.thread,"limit":1,"itemsView":"notLoaded","sortDirection":"desc"})).await?;
            let (method, mut params) = follow_up_request(&self.thread, &text, &turns)?;
            if method == "turn/start"
                && let Some(defaults) = standalone
            {
                params["_kiteStandalone"] = defaults;
            }
            self.request(method, params).await?;
        } else {
            let reply = {
                let observed = lock(&self.runtime);
                if observed.closed {
                    return Err(Error::Remote("backend disconnected".into()));
                }
                observed.state.question_reply(id, answers)?
            };
            self.write(reply).await?;
        }
        self.mutate_runtime_if_open(|state| state.answered(id));
        Ok(())
    }
    pub async fn approve(&self, id: &str, choice: u32) -> Result<(), Error> {
        let reply = {
            let observed = lock(&self.runtime);
            if observed.closed {
                return Err(Error::Remote("backend disconnected".into()));
            }
            observed.state.approval_reply(id, choice)?
        };
        self.write(reply).await?;
        self.mutate_runtime_if_open(|state| state.answered(id));
        Ok(())
    }
    pub fn is_closed(&self) -> bool {
        self.rpc.closed.load(Ordering::SeqCst)
    }
    async fn write(&self, value: Value) -> Result<(), Error> {
        self.rpc.write(value).await
    }
    pub async fn request(&self, method: &str, params: Value) -> Result<Value, Error> {
        self.rpc.request(method, params).await
    }
    pub async fn interrupt(&self) -> Result<(), Error> {
        let turns = self
            .request(
                "thread/turns/list",
                json!({"threadId":self.thread,"limit":1,"itemsView":"notLoaded","sortDirection":"desc"}),
            )
            .await?;
        if let Some(params) = interrupt_request(&self.thread, &turns)? {
            self.request("turn/interrupt", params).await?;
        }
        Ok(())
    }
    pub async fn send(
        &self,
        blocks: &[Block],
        selected: &Selection,
        skills: &[Skill],
    ) -> Result<(), Error> {
        self.send_with_params(blocks, selected, skills, None).await
    }
    pub async fn send_with_params(
        &self,
        blocks: &[Block],
        selected: &Selection,
        skills: &[Skill],
        standalone: Option<Value>,
    ) -> Result<(), Error> {
        let selected = selection(&self.models, selected)?;
        let model = self
            .models
            .iter()
            .find(|m| m.model == selected.model)
            .ok_or(Error::Invalid("model unavailable"))?;
        let input = turn_input(blocks, skills, model)?;
        if self.rpc.is_disconnected() || lock(&self.runtime).closed {
            return Err(Error::Remote("backend disconnected".into()));
        }
        // A missing field retains the thread's current policy. Explicitly
        // choosing the host setting must send its current concrete value.
        let current =
            if !self.managed_settings && selected.settings.values().any(|v| v == "default") {
                Some(
                    self.request("config/read", json!({"includeLayers":false}))
                        .await?,
                )
            } else {
                None
            };
        let mut params = json!({"threadId":self.thread,"input":input,"model":selected.model,"effort":selected.effort});
        if let Some(tier) = selected.service_tier {
            params["serviceTier"] = json!(tier);
        }
        settings::apply(
            &mut params,
            &selected.settings,
            self.managed_settings,
            current
                .as_ref()
                .map_or(&self.configuration, |row| &row["config"]),
            &lock(&self.settings),
        )?;
        let unanswered = {
            let observed = lock(&self.runtime);
            if observed.closed {
                return Err(Error::Remote("backend disconnected".into()));
            }
            observed.state.unanswered_question_replies()
        };
        for (id, reply) in unanswered {
            self.write(reply).await?;
            if !self.mutate_runtime_if_open(|state| state.answered(&id)) {
                return Err(Error::Remote("backend disconnected".into()));
            }
        }
        if !self.mutate_runtime_if_open(|state| state.begin()) {
            return Err(Error::Remote("backend disconnected".into()));
        }
        if let Some(defaults) = standalone {
            params["_kiteStandalone"] = defaults;
        }
        if let Err(error) = self.request("turn/start", params).await {
            self.mutate_runtime_if_open(|state| state.failed(error.to_string()));
            return Err(error);
        }
        if !self.mutate_runtime_if_open(|state| state.accepted()) {
            return Err(Error::Remote("backend disconnected".into()));
        }
        for _ in 0..3 {
            let _ = self.observe_thread().await;
            if self.subscribed.load(Ordering::SeqCst) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        Ok(())
    }
}

fn interrupt_request(thread: &str, turns: &Value) -> Result<Option<Value>, Error> {
    let latest = turns["data"]
        .as_array()
        .ok_or(Error::Invalid("active turn list unavailable"))?
        .first();
    match latest.map(|turn| turn["status"].as_str()) {
        Some(Some("inProgress")) => {
            let turn = latest.unwrap()["id"]
                .as_str()
                .filter(|id| !id.trim().is_empty())
                .ok_or(Error::Invalid("active turn identity unavailable"))?;
            Ok(Some(json!({"threadId":thread,"turnId":turn})))
        }
        None | Some(Some("completed" | "failed" | "interrupted")) => Ok(None),
        _ => Err(Error::Invalid("active turn status unavailable")),
    }
}

/// `turn/start` input: harness owners translate these entries into their own
/// native prompt blocks, ACP included.
fn turn_input(blocks: &[Block], skills: &[Skill], model: &Model) -> Result<Vec<Value>, Error> {
    let mut input = vec![json!({"type":"text","text":envelope::encode(blocks)?})];
    for skill in skills {
        input.push(json!({"type":"skill","name":skill.name,"path":skill.path}));
    }
    for block in blocks {
        let Block::Attachment(a) = block else {
            continue;
        };
        if a.mime.starts_with("image/") {
            if !model.input_modalities.iter().any(|v| v == "image") {
                return Err(Error::Invalid("selected model does not accept images"));
            }
            input.push(json!({"type":"localImage","path":a.path}));
        } else if a.mime.starts_with("audio/")
            && model.input_modalities.iter().any(|v| v == "audio")
        {
            input.push(json!({"type":"localAudio","path":a.path}));
        }
    }
    Ok(input)
}

/// The blocks of one user message: explicit skills are mentioned before its text.
pub fn prompt_blocks(text: &str, files: &[Attachment], skills: &[Skill]) -> Vec<Block> {
    let mentions = skills
        .iter()
        .map(|s| format!("${}", s.name))
        .collect::<Vec<_>>()
        .join(" ");
    let text = match (mentions.is_empty(), text.is_empty()) {
        (true, _) => text.to_owned(),
        (false, true) => mentions,
        (false, false) => format!("{mentions}\n\n{text}"),
    };
    let mut blocks = Vec::with_capacity(files.len() + 1);
    if !text.is_empty() {
        blocks.push(Block::Text(text));
    }
    blocks.extend(files.iter().cloned().map(Block::Attachment));
    blocks
}

fn follow_up_request(
    thread: &str,
    text: &str,
    turns: &Value,
) -> Result<(&'static str, Value), Error> {
    let latest = turns["data"]
        .as_array()
        .and_then(|v| v.first())
        .ok_or(Error::Invalid("question thread state unavailable"))?;
    let input = json!([{"type":"text","text":text}]);
    match latest["status"].as_str() {
        Some("inProgress") => {
            let turn = latest["id"]
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or(Error::Invalid("active turn identity unavailable"))?;
            Ok((
                "turn/steer",
                json!({"threadId":thread,"expectedTurnId":turn,"input":input}),
            ))
        }
        Some("completed" | "failed" | "interrupted") => {
            Ok(("turn/start", json!({"threadId":thread,"input":input})))
        }
        _ => Err(Error::Invalid("question thread state unavailable")),
    }
}

pub fn selection(models: &[Model], selected: &Selection) -> Result<Selection, Error> {
    let model = models
        .iter()
        .find(|m| m.model == selected.model)
        .or_else(|| models.iter().find(|m| m.is_default))
        .ok_or(Error::Invalid("no available models"))?;
    let effort = if model
        .supported_reasoning_efforts
        .iter()
        .any(|e| e.reasoning_effort == selected.effort)
    {
        &selected.effort
    } else {
        &model.default_reasoning_effort
    };
    Ok(Selection {
        model: model.model.clone(),
        effort: effort.clone(),
        service_tier: selected
            .service_tier
            .as_deref()
            .map(|tier| model.service_tier(tier).unwrap_or(STANDARD_SPEED).into()),
        settings: selected.settings.clone(),
    })
}

async fn read_json(reader: &mut (impl AsyncBufRead + Unpin)) -> Result<Value, Error> {
    let mut bytes = Vec::new();
    loop {
        let buffer = reader.fill_buf().await?;
        if buffer.is_empty() {
            return Err(Error::Remote("incomplete backend response".into()));
        }
        let end = buffer.iter().position(|b| *b == b'\n').map(|p| p + 1);
        let count = end.unwrap_or(buffer.len());
        if bytes.len() + count > MAX_LINE {
            return Err(Error::Invalid("backend response too large"));
        }
        bytes.extend_from_slice(&buffer[..count]);
        reader.consume(count);
        if end.is_some() {
            return Ok(serde_json::from_slice(&bytes)?);
        }
    }
}

pub async fn upload(
    ssh: &Session,
    local: &str,
    id: &str,
    name: &str,
    mime: &str,
    progress: impl Fn(u64),
) -> Result<Attachment, Error> {
    let name: String = name
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '/' | '\\'))
        .take(80)
        .collect();
    if name.is_empty()
        || matches!(name.as_str(), "." | "..")
        || name.len() > 180
        || mime.len() > 128
    {
        return Err(Error::Invalid("attachment metadata"));
    }
    let mut file = tokio::fs::File::open(Path::new(local)).await?;
    let meta = file.metadata().await?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_FILE {
        return Err(Error::Invalid("attachment size; maximum 25 MiB"));
    }
    let size = meta.len();
    let mut checksum = openssl::sha::Sha256::new();
    let mut buf = vec![0u8; 65536];
    let mut read = 0u64;
    loop {
        let n = file.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        checksum.update(&buf[..n]);
        read += n as u64;
        if read > size {
            return Err(Error::Invalid("attachment changed"));
        }
    }
    if read != size {
        return Err(Error::Invalid("attachment changed"));
    }
    let digest = hex::encode(checksum.finish());
    use tokio::io::AsyncSeekExt;
    file.rewind().await?;
    let command = helper_command(&format!(
        "upload --id {} --name {} --size {size} --sha256 {}",
        quote(id),
        quote(&name),
        quote(&digest)
    ));
    tokio::time::timeout(Duration::from_secs(120), async {
        let mut stream = ssh.open_command(&command).await?;
        let mut sent = 0u64;
        while sent < size {
            let n = file.read(&mut buf).await?;
            if n == 0 {
                return Err(Error::Invalid("attachment changed"));
            }
            let n = n.min((size - sent) as usize);
            stream.write_all(&buf[..n]).await?;
            sent += n as u64;
            progress(sent);
        }
        stream.flush().await?;
        let reply = read_json(&mut BufReader::new(stream)).await?;
        if reply["sha256"] != digest || reply["size"] != size {
            return Err(Error::Invalid("upload receipt mismatch"));
        }
        let path = reply["path"]
            .as_str()
            .filter(|p| p.starts_with('/'))
            .ok_or(Error::Invalid("upload path"))?;
        Ok(Attachment {
            id: id.into(),
            name,
            mime: mime.into(),
            size,
            path: path.into(),
        })
    })
    .await
    .map_err(|_| Error::Timeout)?
}

/// Fetch only content-addressed images previously projected by the host adapter.
pub async fn download_image(ssh: &Session, id: &str) -> Result<Vec<u8>, Error> {
    if id.len() != 64
        || !id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err(Error::Invalid("image identity"));
    }
    tokio::time::timeout(Duration::from_secs(60), async {
        let mut stream = ssh
            .open_command(&helper_command(&format!("image-read --id {}", quote(id))))
            .await?;
        // This is a download-only channel. EOF releases the Node client's stdin
        // task so its runtime can exit and the reader can observe completion.
        stream.shutdown().await?;
        let mut bytes = Vec::new();
        stream.take(MAX_FILE + 1).read_to_end(&mut bytes).await?;
        if bytes.is_empty()
            || bytes.len() as u64 > MAX_FILE
            || hex::encode(openssl::sha::sha256(&bytes)) != id
        {
            return Err(Error::Invalid("image download incomplete or changed"));
        }
        Ok(bytes)
    })
    .await
    .map_err(|_| Error::Timeout)?
}

pub async fn download_attachment(ssh: &Session, file: &Attachment) -> Result<Vec<u8>, Error> {
    download_file(ssh, file, false).await
}

/// Only a dedicated thumbnail command may be used for speculative list reads.
pub async fn download_thumbnail(ssh: &Session, file: &Attachment) -> Result<Vec<u8>, Error> {
    download_file(ssh, file, true).await
}

async fn download_file(
    ssh: &Session,
    file: &Attachment,
    thumbnail: bool,
) -> Result<Vec<u8>, Error> {
    let generated = thumbnail && file.path == format!("kite-image:{}", file.id);
    if file.id.len() != if generated { 64 } else { 32 }
        || !file
            .id
            .bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        || file.size > MAX_FILE
    {
        return Err(Error::Invalid("attachment identity or size"));
    }
    let (action, limit, seconds) = if thumbnail {
        ("attachment-thumbnail", MAX_THUMBNAIL, 12)
    } else {
        ("attachment-read", MAX_FILE, 60)
    };
    tokio::time::timeout(Duration::from_secs(seconds), async {
        let mut stream = ssh
            .open_command(&helper_command(&format!(
                "{action} --id {} --name {}",
                quote(&file.id),
                quote(&file.name)
            )))
            .await?;
        stream.shutdown().await?;
        let mut reader = BufReader::new(stream);
        let header = read_json(&mut (&mut reader).take(2048)).await?;
        let size = header["size"]
            .as_u64()
            .filter(|size| *size > 0 && *size <= limit)
            .ok_or(Error::Invalid("attachment size"))?;
        let source_size = if thumbnail {
            header["sourceSize"]
                .as_u64()
                .filter(|n| header["id"] == file.id && *n > 0 && *n <= MAX_FILE)
                .ok_or(Error::Invalid("thumbnail source"))?
        } else {
            size
        };
        if header["name"] != file.name || file.size != 0 && source_size != file.size {
            return Err(Error::Invalid("attachment metadata changed"));
        }
        let mut bytes = Vec::new();
        reader.take(size + 1).read_to_end(&mut bytes).await?;
        if bytes.len() as u64 != size
            || thumbnail && (!bytes.starts_with(b"RIFF") || bytes.get(8..12) != Some(b"WEBP"))
            || header["sha256"] != hex::encode(openssl::sha::sha256(&bytes))
        {
            return Err(Error::Invalid("attachment download incomplete or changed"));
        }
        Ok(bytes)
    })
    .await
    .map_err(|_| Error::Timeout)?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn interruption_uses_only_the_current_active_turn() {
        assert_eq!(
            interrupt_request(
                "owned-thread",
                &json!({"data":[{"id":"active","status":"inProgress"}]})
            )
            .unwrap(),
            Some(json!({"threadId":"owned-thread","turnId":"active"}))
        );
        for status in ["completed", "failed", "interrupted"] {
            // A stale stop tap must neither interrupt an old turn nor start a new one.
            assert_eq!(
                interrupt_request(
                    "owned-thread",
                    &json!({"data":[{"id":"done","status":status}]})
                )
                .unwrap(),
                None
            );
        }
        assert_eq!(
            interrupt_request("new-thread", &json!({"data":[]})).unwrap(),
            None
        );
        for invalid in [
            json!({}),
            json!({"data":[{"status":"inProgress"}]}),
            json!({"data":[{"id":" ","status":"inProgress"}]}),
            json!({"data":[{"id":"unknown","status":"unknown"}]}),
        ] {
            assert!(interrupt_request("owned-thread", &invalid).is_err());
        }
    }

    #[test]
    fn explicit_skills_and_attachments_share_one_turn_input() {
        let skills = vec![Skill {
            name: "report".into(),
            description: "Write a report".into(),
            path: "/skills/report/SKILL.md".into(),
            display_name: Some("Project progress report".into()),
            short_description: Some("Summarize project progress".into()),
        }];
        let files = vec![Attachment {
            id: "a".into(),
            name: "sample.png".into(),
            mime: "image/png".into(),
            size: 3,
            path: "/uploads/sample.png".into(),
        }];
        let model = Model {
            model: "model".into(),
            display_name: "Model".into(),
            description: String::new(),
            hidden: false,
            is_default: true,
            default_reasoning_effort: "low".into(),
            supported_reasoning_efforts: vec![],
            input_modalities: vec!["text".into(), "image".into()],
            service_tiers: vec![],
            default_service_tier: None,
        };
        let blocks = prompt_blocks("Explain this", &files, &skills);
        assert_eq!(
            blocks,
            vec![
                Block::Text("$report\n\nExplain this".into()),
                Block::Attachment(files[0].clone()),
            ]
        );
        let input = turn_input(&blocks, &skills, &model).unwrap();
        assert_eq!(
            input[0],
            json!({"type":"text","text":envelope::encode(&blocks).unwrap()})
        );
        assert_eq!(
            input[1],
            json!({"type":"skill","name":"report","path":"/skills/report/SKILL.md"})
        );
        assert_eq!(
            input[2],
            json!({"type":"localImage","path":"/uploads/sample.png"})
        );
        assert_eq!(
            prompt_blocks("", &[], &skills),
            vec![Block::Text("$report".into())]
        );
        let plain = prompt_blocks("plain text", &[], &[]);
        assert_eq!(plain, vec![Block::Text("plain text".into())]);
        assert_eq!(
            turn_input(&plain, &[], &model).unwrap(),
            vec![json!({"type":"text","text":"plain text"})]
        );
    }
    #[tokio::test]
    async fn rpc_frames_are_bounded_and_require_complete_json() {
        assert!(
            read_json(&mut BufReader::new(&b"{\"id\":1}"[..]))
                .await
                .is_err()
        );
        assert!(
            read_json(&mut BufReader::new(&vec![b'x'; MAX_LINE + 1][..]))
                .await
                .is_err()
        );
        let mut r = BufReader::new(&b"{\"id\":1}\n{\"id\":2}\n"[..]);
        assert_eq!(read_json(&mut r).await.unwrap()["id"], 1);
        assert_eq!(read_json(&mut r).await.unwrap()["id"], 2);
    }
    #[test]
    fn every_attachment_reaches_history_while_natively_readable_ones_also_go_natively() {
        let file = |name: &str, mime: &str| Attachment {
            id: name.into(),
            name: name.into(),
            mime: mime.into(),
            size: 3,
            path: format!("/uploads/{name}"),
        };
        let files = [file("a.png", "image/png"), file("b.txt", "text/plain")];
        let model = Model {
            model: "model".into(),
            display_name: "Model".into(),
            description: String::new(),
            hidden: false,
            is_default: true,
            default_reasoning_effort: "low".into(),
            supported_reasoning_efforts: vec![],
            input_modalities: vec!["image".into()],
            service_tiers: vec![],
            default_service_tier: None,
        };
        let blocks = prompt_blocks("Look", &files, &[]);
        let input = turn_input(&blocks, &[], &model).unwrap();
        assert_eq!(input.len(), 2);
        assert_eq!(input[1]["type"], "localImage");
        assert_eq!(envelope::decode(input[0]["text"].as_str().unwrap()), blocks);
    }

    struct TrackedStream {
        inner: tokio::io::DuplexStream,
        dropped: Arc<AtomicBool>,
        on_drop: Option<oneshot::Sender<()>>,
        write_blocked: Option<Arc<tokio::sync::Notify>>,
    }

    impl Drop for TrackedStream {
        fn drop(&mut self) {
            self.dropped.store(true, Ordering::SeqCst);
            if let Some(tx) = self.on_drop.take() {
                let _ = tx.send(());
            }
        }
    }

    impl AsyncRead for TrackedStream {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_read(cx, buf)
        }
    }

    impl AsyncWrite for TrackedStream {
        fn poll_write(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            let poll = std::pin::Pin::new(&mut self.inner).poll_write(cx, buf);
            if poll.is_pending()
                && let Some(notify) = &self.write_blocked
            {
                notify.notify_one();
            }
            poll
        }
        fn poll_flush(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_flush(cx)
        }
        fn poll_shutdown(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
        }
    }

    async fn serve_handshake(
        peer: tokio::io::DuplexStream,
        thread: &str,
        loaded_threads: Vec<String>,
    ) -> tokio::io::DuplexStream {
        let mut reader = BufReader::new(peer);
        loop {
            let request = read_json(&mut reader).await.expect("handshake request");
            let method = request["method"].as_str().unwrap_or_default();
            if method == "initialized" {
                continue;
            }
            let id = request["id"].as_str().unwrap().to_owned();
            let result = match method {
                "initialize" => json!({"serverInfo":{"name":"test-backend"}}),
                "model/list" => json!({
                    "data": [{
                        "model": "test-model",
                        "displayName": "Test",
                        "description": "",
                        "hidden": false,
                        "isDefault": true,
                        "defaultReasoningEffort": "high",
                        "supportedReasoningEfforts": [{"reasoningEffort":"high","description":"High"}],
                        "inputModalities": ["text"]
                    }],
                    "nextCursor": null
                }),
                "thread/loaded/list" => json!({"data": loaded_threads}),
                "config/read" => json!({
                    "config": {
                        "model": "test-model",
                        "model_reasoning_effort": "high",
                        "session_settings": []
                    }
                }),
                "thread/resume" => {
                    let response = json!({
                        "id": id,
                        "result": {"thread": {"id": thread, "status": {"type": "idle"}}}
                    });
                    let mut line = serde_json::to_vec(&response).unwrap();
                    line.push(b'\n');
                    reader.get_mut().write_all(&line).await.unwrap();
                    reader.get_mut().flush().await.unwrap();
                    // Handle the follow-up `thread/turns/list` sent by `observe_thread` for idle threads.
                    let turns_req = read_json(&mut reader)
                        .await
                        .expect("idle observe_thread turns probe");
                    assert_eq!(turns_req["method"], "thread/turns/list");
                    let turns_resp = json!({
                        "id": turns_req["id"],
                        "result": {"data": []}
                    });
                    let mut line = serde_json::to_vec(&turns_resp).unwrap();
                    line.push(b'\n');
                    reader.get_mut().write_all(&line).await.unwrap();
                    reader.get_mut().flush().await.unwrap();
                    return reader.into_inner();
                }
                other => panic!("unexpected handshake method {other}"),
            };
            let response = json!({"id": id, "result": result});
            let mut line = serde_json::to_vec(&response).unwrap();
            line.push(b'\n');
            reader.get_mut().write_all(&line).await.unwrap();
            reader.get_mut().flush().await.unwrap();
            if method == "thread/loaded/list" && !loaded_threads.iter().any(|t| t == thread) {
                return reader.into_inner();
            }
        }
    }

    #[tokio::test]
    async fn peer_eof_releases_underlying_stream_while_client_is_retained() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let peer = server_task.await.unwrap();
        assert!(!dropped.load(Ordering::SeqCst));
        assert!(!client.is_closed());

        // Start an in-flight RPC and drop the peer mid-flight: the pending request
        // must fail cleanly, and the underlying stream must drop immediately even
        // while `client` is still held alive.
        let pending_client = client.clone();
        let in_flight =
            tokio::spawn(async move { pending_client.request("slow/op", json!({})).await });
        let mut peer_reader = BufReader::new(peer);
        let req = read_json(&mut peer_reader).await.unwrap();
        assert_eq!(req["method"], "slow/op");
        drop(peer_reader);

        let in_flight_err = tokio::time::timeout(Duration::from_secs(2), in_flight)
            .await
            .expect("in-flight request must fail promptly on peer EOF")
            .unwrap()
            .unwrap_err();
        assert!(matches!(in_flight_err, Error::Remote(_)));
        tokio::time::timeout(Duration::from_secs(2), drop_rx)
            .await
            .expect("underlying stream must drop immediately on peer EOF")
            .unwrap();
        assert!(dropped.load(Ordering::SeqCst));
        assert!(client.is_closed());

        // Subsequent RPCs and writes must fail promptly without hanging.
        let req_err = tokio::time::timeout(
            Duration::from_secs(1),
            client.request("account/read", json!({})),
        )
        .await
        .expect("request after EOF must not hang")
        .unwrap_err();
        assert!(matches!(req_err, Error::Remote(_)));
        let write_err = tokio::time::timeout(
            Duration::from_secs(1),
            client.write(json!({"method": "initialized"})),
        )
        .await
        .expect("write after EOF must not hang")
        .unwrap_err();
        assert!(matches!(write_err, Error::Remote(_)));
    }

    #[tokio::test]
    async fn dropping_client_aborts_reader_and_releases_underlying_stream() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Client::from_stream(stream, THREAD).await.unwrap();
        let _peer = server_task.await.unwrap();
        assert!(!dropped.load(Ordering::SeqCst));

        // Dropping Client while the peer stays open must abort the reader task
        // and drop the underlying stream promptly.
        drop(client);
        tokio::time::timeout(Duration::from_secs(2), drop_rx)
            .await
            .expect("underlying stream must drop promptly when Client is dropped")
            .unwrap();
        assert!(dropped.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn peer_eof_aborts_backpressured_write_and_drops_stream_promptly() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(256);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let write_blocked = Arc::new(tokio::sync::Notify::new());
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: Some(write_blocked.clone()),
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let peer = server_task.await.unwrap();

        // Peer stops reading while client writes a payload larger than the 256-byte buffer.
        let writer_client = client.clone();
        let big_payload = "x".repeat(4096);
        let write_task = tokio::spawn(async move {
            writer_client
                .write(json!({"method": "big", "params": {"blob": big_payload}}))
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), write_blocked.notified())
            .await
            .expect("write must hit backpressure");
        assert!(!write_task.is_finished());

        // Peer EOF must abort the blocked write immediately (< 500ms) and drop the stream.
        drop(peer);
        let err = tokio::time::timeout(Duration::from_millis(500), write_task)
            .await
            .expect("blocked write must abort promptly on peer EOF")
            .unwrap()
            .unwrap_err();
        assert!(matches!(err, Error::Remote(_)));
        tokio::time::timeout(Duration::from_millis(500), drop_rx)
            .await
            .expect("underlying stream must drop promptly after EOF aborts blocked write")
            .unwrap();
        assert!(dropped.load(Ordering::SeqCst));
        assert!(client.is_closed());
    }

    #[tokio::test]
    async fn cancelled_backpressured_write_discards_writer_and_tears_down_session() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(256);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let write_blocked = Arc::new(tokio::sync::Notify::new());
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: Some(write_blocked.clone()),
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let mut peer = server_task.await.unwrap();

        let writer_client = client.clone();
        let big_payload = "y".repeat(4096);
        let write_task = tokio::spawn(async move {
            writer_client
                .write(json!({"method": "big", "params": {"blob": big_payload}}))
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), write_blocked.notified())
            .await
            .expect("write must hit backpressure");

        // Cancel the in-flight write mid-backpressure: WriteGuard must discard the
        // writer (never reusing partial state) and trigger full teardown.
        write_task.abort();
        let _ = write_task.await;

        tokio::time::timeout(Duration::from_millis(500), drop_rx)
            .await
            .expect("cancelling mid-write must drop the underlying stream promptly")
            .unwrap();
        assert!(dropped.load(Ordering::SeqCst));

        // Subsequent RPCs must fail fast with disconnected error, never writing to the peer.
        let req_err = tokio::time::timeout(
            Duration::from_millis(500),
            client.request("after/cancel", json!({})),
        )
        .await
        .expect("request after cancelled write must fail fast")
        .unwrap_err();
        assert!(matches!(req_err, Error::Remote(_)));
        assert!(client.is_closed());

        // Peer only sees the partial prefix written prior to cancel, then EOF (no second frame).
        let mut remaining = Vec::new();
        tokio::time::timeout(Duration::from_millis(500), peer.read_to_end(&mut remaining))
            .await
            .expect("peer must observe EOF after discarded writer drops")
            .unwrap();
        assert!(
            !String::from_utf8_lossy(&remaining).contains("after/cancel"),
            "subsequent request must never write onto discarded writer"
        );
    }

    #[tokio::test]
    async fn observer_retains_final_disconnect_state_even_after_client_dropped() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let mut peer = server_task.await.unwrap();
        let mut observer = client.observer();
        let initial_history = observer.borrow_and_update().1;

        // Put client into active Responding phase with a streamed message.
        for event in [
            json!({"method":"turn/started","params":{"threadId":THREAD,"turn":{"id":"turn-1"}}}),
            json!({"method":"item/started","params":{"threadId":THREAD,"turnId":"turn-1","item":{"id":"msg-1","type":"agentMessage","phase":"final_answer"}}}),
            json!({"method":"item/agentMessage/delta","params":{"threadId":THREAD,"turnId":"turn-1","itemId":"msg-1","delta":"Partial"}}),
        ] {
            let mut line = serde_json::to_vec(&event).unwrap();
            line.push(b'\n');
            peer.write_all(&line).await.unwrap();
        }
        peer.flush().await.unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while client.phase() != crate::interaction::Activity::Responding {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        assert!(client.has_protected_activity());

        // Drop peer -> wait for `is_closed()` -> drop the ONLY Arc<Client> BEFORE polling observer!
        drop(peer);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !client.is_closed() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        drop(client);
        tokio::time::timeout(Duration::from_secs(2), drop_rx)
            .await
            .expect("stream must drop")
            .unwrap();

        // Observer must still deliver final Failed state, cleared streamed messages,
        // "chat connection closed" error, and advanced history revision via atomic snapshot.
        let _ = observer.borrow_and_update();
        let (final_runtime, closed) = observer.snapshot();
        assert!(closed);
        assert!(final_runtime.history_revision() > initial_history);
        assert_eq!(final_runtime.phase(), crate::interaction::Activity::Failed);
        assert_eq!(
            final_runtime.error.as_deref(),
            Some("chat connection closed")
        );
        assert!(final_runtime.streamed_messages().is_empty());
    }

    #[tokio::test]
    async fn peer_eof_in_idle_phase_clears_pending_non_blocking_question_and_bumps_revision() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let mut peer = server_task.await.unwrap();
        let mut observer = client.observer();

        // Deliver a non-blocking question while the thread remains in Idle phase.
        let question_event = json!({
            "id": "nb-q-1",
            "method": "item/tool/requestUserInput",
            "params": {
                "threadId": THREAD,
                "turnId": "turn-idle",
                "isBlocking": false,
                "questions": [{
                    "id": "choice",
                    "header": "Optional",
                    "question": "Pick if you want",
                    "isOther": false,
                    "options": [{"label": "Yes", "description": "Yes"}]
                }]
            }
        });
        let mut line = serde_json::to_vec(&question_event).unwrap();
        line.push(b'\n');
        peer.write_all(&line).await.unwrap();
        peer.flush().await.unwrap();

        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while client.runtime().question().is_none() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        assert_eq!(client.phase(), crate::interaction::Activity::Idle);
        assert!(client.has_protected_activity());
        let (before_stream_rev, before_history_rev, before_closed) = observer.borrow_and_update();
        assert!(!before_closed);

        // Peer closes while phase is Idle: stale non-blocking question must be cleared
        // and stream revision incremented without fabricating a bogus Failed phase.
        drop(peer);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !client.is_closed() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        tokio::time::timeout(Duration::from_secs(2), drop_rx)
            .await
            .expect("stream must drop on EOF")
            .unwrap();

        let (after_stream_rev, after_history_rev, after_closed) = observer.borrow_and_update();
        assert!(after_closed);
        let (final_runtime, closed) = observer.snapshot();
        assert!(closed);
        assert!(after_stream_rev > before_stream_rev);
        assert_eq!(after_history_rev, before_history_rev);
        assert_eq!(final_runtime.phase(), crate::interaction::Activity::Idle);
        assert!(final_runtime.question().is_none());
        assert!(final_runtime.approval().is_none());
        assert!(!final_runtime.has_protected_activity());
    }

    #[tokio::test]
    async fn cancelled_rpc_requests_always_clean_up_pending_replies_on_drop() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(256);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, _drop_rx) = oneshot::channel();
        let write_blocked = Arc::new(tokio::sync::Notify::new());
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: Some(write_blocked.clone()),
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let peer = server_task.await.unwrap();
        let (peer_read, mut peer_write) = tokio::io::split(peer);
        let mut peer_reader = BufReader::new(peer_read);

        // (a) Cancel request 2 while blocked waiting on the writer mutex held by request 1.
        let c1 = client.clone();
        let big_payload = "z".repeat(4096);
        let req1 =
            tokio::spawn(
                async move { c1.request("first/slow", json!({"blob": big_payload})).await },
            );
        tokio::time::timeout(Duration::from_secs(2), write_blocked.notified())
            .await
            .expect("first request must hit write backpressure");

        let c2 = client.clone();
        let req2 = tokio::spawn(async move { c2.request("second/queued", json!({})).await });
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while lock(&client.rpc.replies).len() < 2 {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        req2.abort();
        let _ = req2.await;
        assert_eq!(
            lock(&client.rpc.replies).len(),
            1,
            "cancelling queued request while waiting for writer lock must remove its pending reply"
        );
        assert!(!client.is_closed());

        // Drain request 1 from peer and verify it still succeeds cleanly.
        let mut line = String::new();
        tokio::time::timeout(Duration::from_secs(2), peer_reader.read_line(&mut line))
            .await
            .expect("peer must read first request")
            .unwrap();
        let req1_json: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(req1_json["method"], "first/slow");
        let mut reply =
            serde_json::to_vec(&json!({"id": req1_json["id"], "result": {"ok": true}})).unwrap();
        reply.push(b'\n');
        peer_write.write_all(&reply).await.unwrap();
        peer_write.flush().await.unwrap();
        let res = tokio::time::timeout(Duration::from_secs(2), req1)
            .await
            .expect("first request must complete")
            .unwrap()
            .unwrap();
        assert_eq!(res["ok"], true);
        assert!(lock(&client.rpc.replies).is_empty());

        // (b) Cancel request 3 AFTER its write completes while awaiting server response.
        let c3 = client.clone();
        let req3 = tokio::spawn(async move { c3.request("third/awaiting", json!({})).await });
        line.clear();
        tokio::time::timeout(Duration::from_secs(2), peer_reader.read_line(&mut line))
            .await
            .expect("peer must read third request")
            .unwrap();
        let req3_json: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(req3_json["method"], "third/awaiting");
        assert_eq!(lock(&client.rpc.replies).len(), 1);
        req3.abort();
        let _ = req3.await;
        assert!(
            lock(&client.rpc.replies).is_empty(),
            "cancelling request while awaiting reply must remove its pending reply"
        );
    }

    #[tokio::test]
    async fn write_deadline_expiry_discards_writer_and_fails_queued_writer_fast() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(256);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let write_blocked = Arc::new(tokio::sync::Notify::new());
        let stream = TrackedStream {
            inner: client_io,
            dropped: dropped.clone(),
            on_drop: Some(drop_tx),
            write_blocked: Some(write_blocked.clone()),
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(
            Client::from_stream_with_deadline(stream, THREAD, Duration::from_millis(80))
                .await
                .unwrap(),
        );
        let mut peer = server_task.await.unwrap();

        // Writer 1 blocks on backpressure; Writer 2 queues on the writer mutex.
        let c1 = client.clone();
        let big_payload = "w".repeat(4096);
        let req1 = tokio::spawn(async move {
            c1.request("timeout/writer", json!({"blob": big_payload}))
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), write_blocked.notified())
            .await
            .expect("writer 1 must hit backpressure");

        let c2 = client.clone();
        let req2 = tokio::spawn(async move { c2.request("queued/contender", json!({})).await });
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while lock(&client.rpc.replies).len() < 2 {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }

        // Real 80ms write deadline expires: Writer 1 gets Timeout, WriteGuard discards writer &
        // fires shutdown, Writer 2 fails fast with disconnected error, stream drops cleanly.
        let err1 = tokio::time::timeout(Duration::from_secs(1), req1)
            .await
            .expect("writer 1 must time out")
            .unwrap()
            .unwrap_err();
        assert!(matches!(err1, Error::Timeout));
        let err2 = tokio::time::timeout(Duration::from_millis(500), req2)
            .await
            .expect("queued writer 2 must fail fast after writer 1 times out")
            .unwrap()
            .unwrap_err();
        assert!(matches!(err2, Error::Remote(_)));

        tokio::time::timeout(Duration::from_millis(500), drop_rx)
            .await
            .expect("stream must drop promptly after write timeout")
            .unwrap();
        assert!(dropped.load(Ordering::SeqCst));
        assert!(client.is_closed());
        assert!(lock(&client.rpc.replies).is_empty());

        let mut remaining = Vec::new();
        tokio::time::timeout(Duration::from_millis(500), peer.read_to_end(&mut remaining))
            .await
            .expect("peer must observe EOF without corrupted queued frame")
            .unwrap();
        assert!(
            !String::from_utf8_lossy(&remaining).contains("queued/contender"),
            "queued contender must never write onto discarded stream"
        );
    }

    async fn serve_handshake_unsubscribed(
        peer: tokio::io::DuplexStream,
        loaded_threads: Vec<String>,
    ) -> tokio::io::DuplexStream {
        let mut reader = BufReader::new(peer);
        loop {
            let request = read_json(&mut reader).await.expect("handshake request");
            let method = request["method"].as_str().unwrap_or_default();
            if method == "initialized" {
                continue;
            }
            let id = request["id"].as_str().unwrap().to_owned();
            if method == "thread/resume" {
                let response = json!({"id": id, "error": "no rollout found for thread id"});
                let mut line = serde_json::to_vec(&response).unwrap();
                line.push(b'\n');
                reader.get_mut().write_all(&line).await.unwrap();
                reader.get_mut().flush().await.unwrap();
                return reader.into_inner();
            }
            let result = match method {
                "initialize" => json!({"serverInfo":{"name":"test-backend"}}),
                "model/list" => json!({
                    "data": [{
                        "model": "test-model",
                        "displayName": "Test",
                        "description": "",
                        "hidden": false,
                        "isDefault": true,
                        "defaultReasoningEffort": "high",
                        "supportedReasoningEfforts": [{"reasoningEffort":"high","description":"High"}],
                        "inputModalities": ["text"]
                    }],
                    "nextCursor": null
                }),
                "thread/loaded/list" => json!({"data": loaded_threads}),
                "config/read" => json!({
                    "config": {
                        "model": "test-model",
                        "model_reasoning_effort": "high",
                        "session_settings": []
                    }
                }),
                other => panic!("unexpected handshake method {other}"),
            };
            let response = json!({"id": id, "result": result});
            let mut line = serde_json::to_vec(&response).unwrap();
            line.push(b'\n');
            reader.get_mut().write_all(&line).await.unwrap();
            reader.get_mut().flush().await.unwrap();
        }
    }

    #[tokio::test]
    async fn observe_thread_after_eof_cannot_resurrect_active_state_on_closed_client() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, _drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped,
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task = tokio::spawn(async move {
            serve_handshake_unsubscribed(server_io, vec![THREAD.into()]).await
        });

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let peer = server_task.await.unwrap();
        assert!(!client.is_observing());
        let observer = client.observer();

        let entered = Arc::new(tokio::sync::Notify::new());
        let proceed = Arc::new(tokio::sync::Notify::new());
        *lock(&client.observe_resume_hook) = Some((entered.clone(), proceed.clone()));

        let observe_client = client.clone();
        let observe_task = tokio::spawn(async move { observe_client.observe_thread().await });

        // Reply to thread/resume with active status so observe_thread hits our hook right before mutating.
        let (peer_read, mut peer_write) = tokio::io::split(peer);
        let mut peer_reader = BufReader::new(peer_read);
        let req = read_json(&mut peer_reader).await.unwrap();
        assert_eq!(req["method"], "thread/resume");
        let mut reply = serde_json::to_vec(&json!({
            "id": req["id"],
            "result": {"thread": {"id": THREAD, "status": {"type": "active"}}}
        }))
        .unwrap();
        reply.push(b'\n');
        peer_write.write_all(&reply).await.unwrap();
        peer_write.flush().await.unwrap();

        tokio::time::timeout(Duration::from_secs(2), entered.notified())
            .await
            .expect("observe_thread did not reach pre-mutation hook");

        // Close peer and wait for reader to complete EOF teardown (closed = true).
        drop(peer_reader);
        drop(peer_write);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !client.is_closed() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }

        // Release observe_thread: hard terminal write barrier must prevent resurrecting Thinking.
        proceed.notify_one();
        let err = tokio::time::timeout(Duration::from_secs(2), observe_task)
            .await
            .expect("observe_thread must finish promptly")
            .unwrap()
            .unwrap_err();
        assert!(matches!(err, Error::Remote(_)));
        assert!(!client.is_observing());
        let (state, closed) = observer.snapshot();
        assert!(closed);
        assert_ne!(state.phase(), crate::interaction::Activity::Thinking);
        assert_eq!(state.phase(), crate::interaction::Activity::Idle);
    }

    #[tokio::test]
    async fn reconcile_async_and_send_after_eof_cannot_mutate_closed_runtime() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, _drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped,
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let peer = server_task.await.unwrap();
        let observer = client.observer();

        // Start a send() whose turn/start hits peer EOF mid-request: reader publishes
        // disconnected ("chat connection closed") + closed = true; send()'s Err branch must NOT
        // overwrite that terminal error or mutate closed state.
        let send_client = client.clone();
        let selection = client.initial.clone();
        let send_task = tokio::spawn(async move {
            send_client
                .send(&[Block::Text("hello".into())], &selection, &[])
                .await
        });
        let (peer_read, peer_write) = tokio::io::split(peer);
        let mut peer_reader = BufReader::new(peer_read);
        let req = read_json(&mut peer_reader).await.unwrap();
        assert_eq!(req["method"], "turn/start");
        drop(peer_reader);
        drop(peer_write);

        let send_err = tokio::time::timeout(Duration::from_secs(2), send_task)
            .await
            .expect("send must fail on peer EOF")
            .unwrap()
            .unwrap_err();
        assert!(matches!(send_err, Error::Remote(_)));
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !client.is_closed() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        let (snapshot_after_eof, closed) = observer.snapshot();
        assert!(closed);
        assert_eq!(
            snapshot_after_eof.phase(),
            crate::interaction::Activity::Failed
        );
        assert_eq!(
            snapshot_after_eof.error.as_deref(),
            Some("chat connection closed")
        );
        let rev_after_eof = (
            snapshot_after_eof.stream_revision(),
            snapshot_after_eof.history_revision(),
        );

        // Calling reconcile_async with a pending question AFTER EOF must not re-inject it.
        let history = crate::async_input::History {
            pending: vec![crate::async_input::Pending {
                turn: "turn-1".into(),
                prompt: crate::interaction::QuestionPrompt {
                    id: "async-q-1".into(),
                    blocking: false,
                    questions: vec![crate::interaction::Question {
                        id: "q1".into(),
                        header: "Late".into(),
                        question: "Should not appear".into(),
                        is_other: true,
                        is_secret: false,
                        is_multi_select: false,
                        options: None,
                    }],
                },
            }],
            answered: vec![],
        };
        client.reconcile_async(&history);
        let (after_reconcile, still_closed) = observer.snapshot();
        assert!(still_closed);
        assert!(after_reconcile.question().is_none());
        assert_eq!(
            (
                after_reconcile.stream_revision(),
                after_reconcile.history_revision()
            ),
            rev_after_eof
        );

        // Calling send() again AFTER EOF must fail immediately without mutating closed runtime.
        let late_send = client
            .send(&[Block::Text("late".into())], &client.initial, &[])
            .await
            .unwrap_err();
        assert!(matches!(late_send, Error::Remote(_)));
        let (after_late_send, still_closed) = observer.snapshot();
        assert!(still_closed);
        assert_eq!(
            after_late_send.phase(),
            crate::interaction::Activity::Failed
        );
        assert_eq!(
            after_late_send.error.as_deref(),
            Some("chat connection closed")
        );
        assert_eq!(
            (
                after_late_send.stream_revision(),
                after_late_send.history_revision()
            ),
            rev_after_eof
        );
    }

    #[tokio::test]
    async fn peer_eof_in_failed_phase_clears_pending_interactions() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let dropped = Arc::new(AtomicBool::new(false));
        let (drop_tx, drop_rx) = oneshot::channel();
        let stream = TrackedStream {
            inner: client_io,
            dropped,
            on_drop: Some(drop_tx),
            write_blocked: None,
        };
        let server_task =
            tokio::spawn(
                async move { serve_handshake(server_io, THREAD, vec![THREAD.into()]).await },
            );

        let client = Arc::new(Client::from_stream(stream, THREAD).await.unwrap());
        let mut peer = server_task.await.unwrap();
        let mut observer = client.observer();

        // Transition runtime to Failed, then attach a non-blocking question so phase remains Failed
        // while pending questions are non-empty.
        for event in [
            json!({"method":"error","params":{"threadId":THREAD,"turnId":"turn-err","willRetry":false,"error":{"message":"upstream boom"}}}),
            json!({"id":"nb-q-failed","method":"item/tool/requestUserInput","params":{"threadId":THREAD,"turnId":"turn-err","isBlocking":false,"questions":[{"id":"choice","header":"Optional","question":"Still there?","isOther":false,"options":[{"label":"Yes","description":"Yes"}]}]}}),
        ] {
            let mut line = serde_json::to_vec(&event).unwrap();
            line.push(b'\n');
            peer.write_all(&line).await.unwrap();
        }
        peer.flush().await.unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while client.runtime().question().is_none()
            || client.phase() != crate::interaction::Activity::Failed
        {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        let (before_stream_rev, _, before_closed) = observer.borrow_and_update();
        assert!(!before_closed);

        drop(peer);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !client.is_closed() {
            assert!(std::time::Instant::now() < deadline);
            tokio::task::yield_now().await;
        }
        tokio::time::timeout(Duration::from_secs(2), drop_rx)
            .await
            .expect("stream must drop on EOF")
            .unwrap();

        let (after_stream_rev, _, after_closed) = observer.borrow_and_update();
        assert!(after_closed);
        let (final_runtime, closed) = observer.snapshot();
        assert!(closed);
        assert!(after_stream_rev > before_stream_rev);
        assert_eq!(final_runtime.phase(), crate::interaction::Activity::Failed);
        assert!(final_runtime.question().is_none());
        assert!(final_runtime.approval().is_none());
    }

    #[tokio::test]
    async fn codex_handshake_pipelines_config_requirements_and_degrades_cleanly_on_error() {
        const THREAD: &str = "12345678-1234-1234-1234-123456789abc";

        async fn run_case(
            requirements_error: bool,
            include_session_settings: bool,
        ) -> (Client, Vec<String>) {
            let (client_io, server_io) = tokio::io::duplex(64 * 1024);
            let server = tokio::spawn(async move {
                let mut reader = BufReader::new(server_io);
                // 1. initialize -> return Codex-style userAgent without serverInfo.
                let init = read_json(&mut reader).await.unwrap();
                assert_eq!(init["method"], "initialize");
                let mut line = serde_json::to_vec(&json!({
                    "id": init["id"],
                    "result": { "userAgent": "codex-app-server/0.177.3" }
                }))
                .unwrap();
                line.push(b'\n');
                reader.get_mut().write_all(&line).await.unwrap();
                reader.get_mut().flush().await.unwrap();

                let initialized = read_json(&mut reader).await.unwrap();
                assert_eq!(initialized["method"], "initialized");

                // 2. Read ALL 4 pipelined requests BEFORE replying to any of them.
                //    If configRequirements/read waited for config/read, this would deadlock.
                let mut wave = Vec::new();
                for _ in 0..4 {
                    wave.push(read_json(&mut reader).await.unwrap());
                }
                let wave_methods: Vec<String> = wave
                    .iter()
                    .map(|req| req["method"].as_str().unwrap().to_owned())
                    .collect();
                for req in wave {
                    let id = req["id"].clone();
                    let response = match req["method"].as_str().unwrap() {
                        "model/list" => json!({
                            "id": id,
                            "result": {
                                "data": [{
                                    "model": "gpt-5.4",
                                    "displayName": "GPT-5.4",
                                    "description": "",
                                    "hidden": false,
                                    "isDefault": true,
                                    "defaultReasoningEffort": "high",
                                    "supportedReasoningEfforts": [{"reasoningEffort":"high","description":"High"}],
                                    "inputModalities": ["text"]
                                }],
                                "nextCursor": null
                            }
                        }),
                        "thread/loaded/list" => json!({
                            "id": id,
                            "result": { "data": [THREAD] }
                        }),
                        "config/read" => {
                            let mut cfg = json!({
                                "model": "gpt-5.4",
                                "model_reasoning_effort": "high",
                                "approval_policy": "on-request",
                                "sandbox_mode": "workspace-write"
                            });
                            if include_session_settings {
                                cfg["session_settings"] = json!([{
                                    "id": "approval_mode",
                                    "name": "Tool approval",
                                    "currentValue": "ask",
                                    "options": [{"value": "ask", "name": "Ask"}]
                                }]);
                            }
                            json!({ "id": id, "result": { "config": cfg } })
                        }
                        "configRequirements/read" => {
                            if requirements_error {
                                json!({
                                    "id": id,
                                    "error": { "code": -32601, "message": "method not found" }
                                })
                            } else {
                                json!({
                                    "id": id,
                                    "result": {
                                        "requirements": {
                                            "allowedApprovalPolicies": ["on-request", "never"],
                                            "allowedSandboxModes": ["workspace-write", "danger-full-access"]
                                        }
                                    }
                                })
                            }
                        }
                        other => panic!("unexpected wave method {other}"),
                    };
                    let mut line = serde_json::to_vec(&response).unwrap();
                    line.push(b'\n');
                    reader.get_mut().write_all(&line).await.unwrap();
                }
                reader.get_mut().flush().await.unwrap();

                // 3. Complete observe_thread (thread/resume + thread/turns/list).
                let resume = read_json(&mut reader).await.unwrap();
                assert_eq!(resume["method"], "thread/resume");
                let mut line = serde_json::to_vec(&json!({
                    "id": resume["id"],
                    "result": { "thread": { "id": THREAD, "status": { "type": "idle" } } }
                }))
                .unwrap();
                line.push(b'\n');
                reader.get_mut().write_all(&line).await.unwrap();
                reader.get_mut().flush().await.unwrap();

                let turns = read_json(&mut reader).await.unwrap();
                assert_eq!(turns["method"], "thread/turns/list");
                let mut line = serde_json::to_vec(&json!({
                    "id": turns["id"],
                    "result": { "data": [] }
                }))
                .unwrap();
                line.push(b'\n');
                reader.get_mut().write_all(&line).await.unwrap();
                reader.get_mut().flush().await.unwrap();
                (reader.into_inner(), wave_methods)
            });

            let client = tokio::time::timeout(
                Duration::from_secs(2),
                Client::from_stream(client_io, THREAD),
            )
            .await
            .expect("pipelined Codex handshake must not deadlock")
            .unwrap();
            let (_peer, methods) = server.await.unwrap();
            (client, methods)
        }

        // Case A: pipelined configRequirements/read succeeds and populates Codex settings.
        let (codex_client, methods) = run_case(false, false).await;
        assert!(methods.iter().any(|m| m == "configRequirements/read"));
        assert!(methods.iter().any(|m| m == "config/read"));
        assert!(!codex_client.managed_settings);
        assert!(
            !codex_client.session_settings().is_empty(),
            "pipelined requirements must populate Codex settings"
        );

        // Case B: configRequirements/read error degrades cleanly without failing handshake.
        let (degraded_client, _) = run_case(true, false).await;
        assert!(!degraded_client.managed_settings);
        assert!(degraded_client.session_settings().is_empty());

        // Case C: explicit session_settings still takes precedence over prefetched requirements.
        let (managed_client, _) = run_case(false, true).await;
        assert!(managed_client.managed_settings);
        let settings = managed_client.session_settings();
        assert_eq!(settings.len(), 1);
        assert_eq!(settings[0].id, "approval_mode");
    }
}
#[test]
fn asynchronous_answers_steer_the_current_turn_and_start_only_after_completion() {
    let (method, params) = follow_up_request(
        "thread",
        "answer",
        &json!({"data":[{"id":"active","status":"inProgress"}]}),
    )
    .unwrap();
    assert_eq!(method, "turn/steer");
    assert_eq!(params["expectedTurnId"], "active");
    assert_eq!(params["threadId"], "thread");
    let (method, params) = follow_up_request(
        "thread",
        "answer",
        &json!({"data":[{"id":"done","status":"completed"}]}),
    )
    .unwrap();
    assert_eq!(method, "turn/start");
    assert!(params.get("expectedTurnId").is_none());
    assert!(follow_up_request("thread", "answer", &json!({"data":[]})).is_err());
    assert!(
        follow_up_request(
            "thread",
            "answer",
            &json!({"data":[{"status":"inProgress"}]})
        )
        .is_err()
    );
}

#[test]
fn compressed_json_decoder_requires_gzip_and_enforces_limit() {
    use std::io::Write;
    assert!(matches!(
        decode_compressed_json(br#"{"facts":[]}"#, 1024),
        Err(Error::Invalid("host JSON response"))
    ));

    let payload = br#"{"facts":[]}"#;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(payload).unwrap();
    let compressed = encoder.finish().unwrap();
    assert_eq!(decode_compressed_json(&compressed, 1024).unwrap(), payload);

    let mut huge = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    huge.write_all(&[b'a'; 128]).unwrap();
    let compressed_huge = huge.finish().unwrap();
    assert!(matches!(
        decode_compressed_json(&compressed_huge, 64),
        Err(Error::Invalid("host JSON response too large"))
    ));
}

/// Native DSH plugin, bundled from strictly checked TypeScript.
pub const DSH_PLUGIN_SOURCE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/dsh-plugin.mjs"));
pub const CLIPBOARD_SOURCE: &str = include_str!(concat!(env!("OUT_DIR"), "/clipboard.js"));
