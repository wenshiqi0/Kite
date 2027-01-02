//! Process-owned domain state, command execution and cancellation.
use crate::AppError;
pub use kite_agent::sessions::{
    DelegationPolicy, GitWorkspace, RuntimeAttachment, RuntimeBackend, SessionDelegation,
    SessionHandoffOrigin,
};
pub use kite_agent::subagents::{AssociatedSession, Subagent, WorkflowStageSummary};
pub use kite_agent::usage::AccountUsageRow;
use kite_agent::{
    Approval, Block, Item, Role,
    composer::skills::SkillDraft,
    composer::{self, Client as ChatClient, Composer, Selection, Upload},
    fingerprint, history, process, providers,
    sessions::{CatalogCache, CatalogWatch, WorkspaceInterest, WorkspaceSnapshot},
};
use kite_ssh::{AuthRegistry, Session, SshError, Target};
use kite_store::{Host, PairedServer, Store};
use kite_stream::{
    MediaSink, StreamConfig,
    control::{Client, Endpoint, Identity, new_device_id, new_pin},
    native::{self, NativeSession},
};
pub use kite_terminal::TerminalBackendKind;
use kite_terminal::{
    TerminalClient,
    api::{Agent, Api as TerminalApi},
    check_terminal_backend,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    future::Future,
    path::PathBuf,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    runtime::Runtime,
    sync::{Mutex as AsyncMutex, Notify, watch},
    task::JoinHandle,
};
mod account_usage;
#[cfg(all(test, feature = "host-node"))]
pub(crate) use account_usage::parse_host_account_usage;
pub use account_usage::{HostAccountUsage, HostAccountUsageStatus};
mod client;
pub mod clipboard;
mod conversation;
mod desktop_handoff;
mod images;
mod recovery;
pub use client::{
    ClientCore, ControlRoomHostSummary, ControlRoomSummary, ControlRoomTelemetrySummary,
};
#[cfg(all(test, feature = "host-node"))]
pub(crate) use desktop_handoff::parse_handoff_response;
pub use desktop_handoff::{DesktopHandoffContext, MAX_HANDOFF_SCREENSHOT_BYTES};
mod worktrees;
pub use worktrees::{CreateWorktreeRequest, Worktree, WorktreeInventory, WorktreeRepo};
#[cfg(all(test, feature = "host-node"))]
pub(crate) use worktrees::{
    build_create_worktree_payload, build_remove_worktree_payload, parse_create_worktree_response,
    parse_remove_worktree_response, parse_worktrees_list,
};
mod key;
mod live;
pub use conversation::{ConversationDelta, ConversationEdit, HistoryStatus, ItemRef, SharedItems};
mod notifications;
mod pending;
mod resources;
mod session_handoff;
#[cfg(all(test, feature = "host-node"))]
pub(crate) use session_handoff::parse_session_handoff_brief;
pub use session_handoff::{
    ExecuteSessionHandoffRequest, MAX_SESSION_HANDOFF_BRIEF_BYTES,
    MAX_SESSION_HANDOFF_PROMPT_BYTES, SessionHandoffBrief, SessionHandoffResult,
};
mod sessions;
pub use sessions::SessionCleanup;
#[cfg(test)]
mod approval_tests;
mod permissions;
#[cfg(test)]
mod recovery_tests;
mod skills;
mod standalone;
pub use standalone::{StandaloneDefaults, StandaloneProvider, StandaloneSettings};
mod subagent_history;
mod swarm;
mod workspace_view;
use crate::{QuestionAnswer, QuestionPrompt, ResponseActivity};
pub use key::ConversationKey;
use key::{AgentKey, agent_source, approval_token, pane_key};
use live::{CoreState, LiveSession, PendingItem};
#[cfg(all(test, feature = "host-node"))]
pub(crate) use notifications::build_push_register_payload;
pub use notifications::{
    AgentNotice, InboxPendingAction, InboxPendingActionKind, PushChannel, PushPrivacyMode,
    PushRegistrationRequest, PushRegistrationStatus,
};
use sessions::SessionBook;
pub use subagent_history::SubagentInspection;
pub use swarm::{
    SwarmAlert, SwarmChannel, SwarmCounts, SwarmEdge, SwarmGoal, SwarmMember, SwarmMessage,
    SwarmPhase, SwarmSnapshot, SwarmStatus, SwarmTask, SwarmThread,
};
pub use workspace_view::{SwarmSubscription, WorkspaceSubscription};

#[derive(Clone, Debug)]
pub struct ConversationSession {
    pub id: String,
    pub provider: String,
    pub title: String,
    pub preview: String,
    pub cwd: Option<String>,
    pub archived: bool,
    pub updated_ms: i64,
    pub created_ms: i64,
    pub agent_id: Option<String>,
    pub status: String,
    pub recorded: bool,
    pub subagents: Vec<kite_agent::subagents::Subagent>,
    pub associated_tasks: Vec<kite_agent::subagents::AssociatedTask>,
    pub subagents_error: bool,
    pub delegation: Option<kite_agent::sessions::SessionDelegation>,
    pub delegated_child: bool,
    pub git_workspace: Option<GitWorkspace>,
    pub handoff: Option<SessionHandoffOrigin>,
    pub workflow_summary: Option<WorkflowStageSummary>,
    pub unread_count: u32,
}

pub trait SecretStorage: Send + Sync {
    fn read(&self, name: &str) -> Result<Option<Vec<u8>>, String>;
    fn write(&self, name: &str, value: &[u8]) -> Result<(), String>;
}
pub trait Observer: Send + Sync {
    /// Other workspaces still receive approvals and status, never chat pages.
    fn history_visible(&self) -> bool {
        true
    }
    fn changed(&self, snapshot: Snapshot);
}

#[derive(Clone, Debug)]
pub struct DeviceKey {
    pub public_key: String,
    pub fingerprint: String,
}
#[derive(Clone, Debug)]
pub struct HostKeyPrompt {
    pub host_id: String,
    pub address: String,
    pub fingerprint: String,
    pub public_key: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionPhase {
    Disconnected,
    Connecting,
    Reconnecting,
    AwaitingTrust,
    Connected,
    Failed,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionStep {
    Idle,
    Ssh,
    TerminalDiscovery,
    TerminalApi,
    Agent,
    Ready,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DesktopPhase {
    Idle,
    Pairing,
    Starting,
    Streaming,
    Stopping,
    Failed,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AgentPause {
    Running,
    Paused,
    Unknown,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailureCode {
    Connection,
    HostNode,
    Authentication,
    HostKeyChanged,
    TerminalMissing,
    TerminalUnsupported,
    TerminalApi,
    Storage,
    InvalidKey,
    InvalidConfiguration,
    Stream,
    AgentStart,
}
#[derive(Clone, Debug)]
pub struct Failure {
    pub code: FailureCode,
    pub details: String,
    pub username: String,
    pub trusted: String,
    pub presented: String,
}
#[derive(Clone, Debug)]
pub struct Desktop {
    pub phase: DesktopPhase,
    pub pin: Option<String>,
    pub pairing_name: Option<String>,
    pub stage: i32,
    pub received: u64,
    pub rendered: u64,
    pub takeover: bool,
    pub width: u32,
    pub height: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub fps: u32,
}
impl Default for Desktop {
    fn default() -> Self {
        Self {
            phase: DesktopPhase::Idle,
            pin: None,
            pairing_name: None,
            stage: 0,
            received: 0,
            rendered: 0,
            takeover: false,
            width: 0,
            height: 0,
            source_width: 0,
            source_height: 0,
            fps: 0,
        }
    }
}
#[derive(Clone, Debug)]
pub struct Snapshot {
    pub revision: u64,
    pub initialized: bool,
    pub key: Option<DeviceKey>,
    pub device_id: String,
    pub hosts: Vec<Host>,
    pub host_connections: Vec<HostConnection>,
    /// Order of the combined inventory. Session details remain in `host_connections`.
    pub workspace_session_order: Vec<ConversationKey>,
    pub workspace_session_sort: SessionSort,
    pub session_sort: SessionSort,
    pub selected_host: Option<String>,
    machine: Option<String>,
    pub connection: ConnectionPhase,
    pub connection_step: ConnectionStep,
    pub pending_key: Option<HostKeyPrompt>,
    pub terminal_backend: TerminalBackendKind,
    pub terminal_version: Option<String>,
    pub terminal_path: Option<String>,
    pub capability: Option<String>,
    pub host_key_fingerprint: Option<String>,
    pub host_resources: Option<crate::resources::HostResources>,
    resources_observed_at: Option<Instant>,
    pub agents: Vec<Agent>,
    pub providers: Vec<providers::Provider>,
    pub sessions: Vec<ConversationSession>,
    // Everything below is a projection of the selected `LiveSession`, rewritten at
    // every publication. Commands change the session, never these fields.
    pub selected_agent: Option<String>,
    pub selected_session: Option<String>,
    context: String,
    pub agent_output: String,
    pub conversation: SharedItems,
    conversation_journal: Arc<std::collections::VecDeque<ConversationEdit>>,
    pub conversation_revision: u64,
    pub conversation_available: bool,
    pub history_status: HistoryStatus,
    pub approval: Option<Approval>,
    pub question: Option<QuestionPrompt>,
    pub response_activity: ResponseActivity,
    pub active_tool: Option<kite_agent::ToolActivity>,
    pub turn_intent: Option<String>,
    pub agent_pause: AgentPause,
    pub composer: Composer,
    pub desktop: Desktop,
    pub failure: Option<Failure>,
    pub notification_revision: u64,
    pub notification_problem: Option<String>,
    pub pending_actions: Vec<InboxPendingAction>,
    pub pending_action_count: u32,
    pub unread_total: u32,
    pub control_room: ControlRoomSummary,
}
impl Default for Snapshot {
    fn default() -> Self {
        Self {
            revision: 0,
            initialized: false,
            key: None,
            device_id: String::new(),
            hosts: Vec::new(),
            host_connections: Vec::new(),
            workspace_session_order: Vec::new(),
            workspace_session_sort: SessionSort::default(),
            session_sort: SessionSort::default(),
            selected_host: None,
            machine: None,
            connection: ConnectionPhase::Disconnected,
            connection_step: ConnectionStep::Idle,
            pending_key: None,
            terminal_backend: TerminalBackendKind::None,
            terminal_version: None,
            terminal_path: None,
            capability: None,
            host_key_fingerprint: None,
            host_resources: None,
            resources_observed_at: None,
            agents: Vec::new(),
            providers: Vec::new(),
            sessions: Vec::new(),
            selected_agent: None,
            selected_session: None,
            context: ConversationKey::unselected_context(None),
            agent_output: String::new(),
            conversation: Arc::new(Vec::new()),
            conversation_journal: Arc::new(std::collections::VecDeque::new()),
            conversation_revision: 0,
            conversation_available: false,
            history_status: HistoryStatus::default(),
            approval: None,
            question: None,
            response_activity: ResponseActivity::Idle,
            active_tool: None,
            turn_intent: None,
            agent_pause: AgentPause::Running,
            composer: Composer::default(),
            desktop: Desktop::default(),
            failure: None,
            notification_revision: 0,
            notification_problem: None,
            pending_actions: Vec::new(),
            pending_action_count: 0,
            unread_total: 0,
            control_room: ControlRoomSummary::default(),
        }
    }
}

#[derive(Clone, Debug)]
pub struct HostConnection {
    pub host_id: String,
    machine: Option<String>,
    pub connection: ConnectionPhase,
    pub connection_step: ConnectionStep,
    pub terminal_backend: TerminalBackendKind,
    pub failure: Option<Failure>,
    pub resources: Option<crate::resources::HostResources>,
    pub sessions: Vec<ConversationSession>,
    pub selected_session: Option<String>,
    pub providers: Vec<providers::Provider>,
    pub session_sort: SessionSort,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub enum SessionSort {
    #[default]
    Newest,
    Oldest,
    RecentActivity,
    Title,
}

pub struct LegacyImport {
    pub source: String,
    pub host: Option<Host>,
    pub trusted_keys: Vec<(String, String)>,
}
const PROVIDER_SCAN_INTERVAL: Duration = Duration::from_secs(120);
/// Idle unselected `ChatClient` proxy LRU target.
const MAX_CHAT_CLIENTS: usize = 3;
/// Hard ceiling on live + in-flight `ChatClient` proxy streams per SSH `Session`
/// (matching `LIVE_LIMIT = 4`, leaving >= 2 guaranteed `stream_slots` out of 6 in
/// `kite-ssh` for short-lived `terminal-api` RPCs and attachment transfers).
const MAX_OPEN_CHAT_CLIENTS: usize = 4;
const CHAT_CLIENT_CAPACITY_ERROR: &str = "Too many active chat sessions are open on this host; wait for a running turn or pending request to finish, then retry.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ConnectOutcome {
    Pending,
    Installed,
    Cancelled,
}

struct ConnectingSlot {
    token: u64,
    generation: u64,
    invalidation_epoch: u64,
    done_tx: Arc<watch::Sender<ConnectOutcome>>,
    done_rx: watch::Receiver<ConnectOutcome>,
    cancelled: bool,
}

struct ConnectSlotGuard<'a> {
    slots: &'a Mutex<BTreeMap<AgentKey, ConnectingSlot>>,
    key: AgentKey,
    token: u64,
    active: bool,
}

impl ConnectSlotGuard<'_> {
    /// Removes the slot under the caller's `chat_clients` synchronization and returns
    /// whether the connect remained valid/uncancelled plus the waiter notifier.
    fn finish(mut self) -> (bool, Option<Arc<watch::Sender<ConnectOutcome>>>) {
        self.active = false;
        let mut slots = lock(self.slots);
        if slots.get(&self.key).is_some_and(|s| s.token == self.token) {
            let slot = slots.remove(&self.key).expect("connecting slot present");
            (!slot.cancelled, Some(slot.done_tx))
        } else {
            (false, None)
        }
    }
}

impl Drop for ConnectSlotGuard<'_> {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        let done_tx = {
            let mut slots = lock(self.slots);
            if slots.get(&self.key).is_some_and(|s| s.token == self.token) {
                slots.remove(&self.key).map(|slot| slot.done_tx)
            } else {
                None
            }
        };
        if let Some(done_tx) = done_tx {
            let _ = done_tx.send(ConnectOutcome::Cancelled);
        }
    }
}

#[cfg(test)]
struct RuntimeWatcherHook {
    entered_coalesce: Arc<Notify>,
    proceed_after_coalesce: Arc<Notify>,
}

#[derive(Default)]
struct ProviderScanState {
    generation: u64,
    last_scan: Option<Instant>,
    harness_agents: Vec<Agent>,
}

impl ProviderScanState {
    fn invalidate(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.last_scan = None;
    }

    fn finish_scan(&mut self, started_generation: u64, at: Instant, harness_agents: Vec<Agent>) {
        if self.generation == started_generation {
            self.last_scan = Some(at);
            self.harness_agents = harness_agents;
        }
    }
}

struct Connected {
    machine: Option<String>,
    generation: u64,
    host: Host,
    ssh: Arc<Session>,
    terminal: TerminalClient,
    version: Option<String>,
    path: Option<String>,
    capability: Option<String>,
    provider_scan: Mutex<ProviderScanState>,
}
impl Connected {
    fn terminal_path_arg(&self) -> &str {
        self.path.as_deref().unwrap_or("none")
    }
    fn invalidate_provider_scan(&self) {
        lock(&self.provider_scan).invalidate();
    }
}

fn should_scan_providers(
    force: bool,
    last_scan: Option<Instant>,
    now: Instant,
    has_cached_harness_agents: bool,
    has_pending_starts: bool,
    has_active_harness_session: bool,
    interval: Duration,
) -> bool {
    force
        || has_cached_harness_agents
        || has_pending_starts
        || has_active_harness_session
        || last_scan.is_none_or(|t| now.saturating_duration_since(t) >= interval)
}
struct DesktopJob {
    cancel: watch::Sender<bool>,
    task: JoinHandle<()>,
}
struct PendingPair {
    client: Client,
    pin: String,
    generation: u64,
}
struct PendingAgentStart {
    pane: String,
    workspace: String,
    since: Instant,
    conversation: Option<ConversationKey>,
}

const STOP_DESKTOP_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Default)]
struct DocumentPersister {
    session_book_dirty_seq: AtomicU64,
    session_book_flushed_seq: AtomicU64,
    session_book_async_lock: AsyncMutex<()>,
    session_book_write_lock: Mutex<()>,
    notifications_dirty_seq: AtomicU64,
    notifications_flushed_seq: AtomicU64,
    notifications_async_lock: AsyncMutex<()>,
    notifications_write_lock: Mutex<()>,
    hosts_dirty_seq: AtomicU64,
    hosts_flushed_seq: AtomicU64,
    hosts_async_lock: AsyncMutex<()>,
    hosts_write_lock: Mutex<()>,
}

impl DocumentPersister {
    fn mark_session_book_dirty(&self) -> u64 {
        self.session_book_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1
    }

    fn current_session_book_dirty_seq(&self) -> u64 {
        self.session_book_dirty_seq.load(Ordering::SeqCst)
    }

    fn persist_session_book_sync(
        &self,
        book: &Arc<Mutex<SessionBook>>,
        store: &Arc<Mutex<Option<Store>>>,
    ) -> Result<(), AppError> {
        let _write = lock(&self.session_book_write_lock);
        let seq = self.session_book_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let dir = lock(store).as_ref().map(|s| s.directory().to_path_buf());
        let Some(dir) = dir else {
            return Ok(());
        };
        let bytes = {
            let guard = lock(book);
            serde_json::to_vec(&*guard).map_err(kite_store::StoreError::Json)?
        };
        kite_store::write_document_bytes(&dir, "sessions", &bytes)?;
        self.session_book_flushed_seq
            .fetch_max(seq, Ordering::Release);
        Ok(())
    }

    async fn flush_session_book_to(
        self: &Arc<Self>,
        target_seq: u64,
        book: Arc<Mutex<SessionBook>>,
        store: Arc<Mutex<Option<Store>>>,
    ) -> Result<(), AppError> {
        if self.session_book_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let _async_guard = self.session_book_async_lock.lock().await;
        if self.session_book_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let persister = self.clone();
        core_runtime()?
            .spawn_blocking(move || -> Result<(), AppError> {
                let _write = lock(&persister.session_book_write_lock);
                if persister.session_book_flushed_seq.load(Ordering::Acquire) >= target_seq {
                    return Ok(());
                }
                let seq = persister.session_book_dirty_seq.load(Ordering::SeqCst);
                let dir = lock(&store).as_ref().map(|s| s.directory().to_path_buf());
                let Some(dir) = dir else {
                    return Ok(());
                };
                let bytes = {
                    let guard = lock(&book);
                    serde_json::to_vec(&*guard).map_err(kite_store::StoreError::Json)?
                };
                kite_store::write_document_bytes(&dir, "sessions", &bytes)?;
                persister
                    .session_book_flushed_seq
                    .fetch_max(seq, Ordering::Release);
                Ok(())
            })
            .await
            .map_err(|_| AppError::State("session persistence interrupted".into()))?
    }

    fn mark_notifications_dirty(&self) -> u64 {
        self.notifications_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1
    }

    fn lock_notifications_write(&self) -> std::sync::MutexGuard<'_, ()> {
        lock(&self.notifications_write_lock)
    }

    fn persist_notifications_locked(
        &self,
        _write: &std::sync::MutexGuard<'_, ()>,
        inbox: &notifications::NotificationInbox,
        store: &Arc<Mutex<Option<Store>>>,
    ) -> Result<(), AppError> {
        let seq = self.notifications_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let dir = lock(store)
            .as_ref()
            .map(|s| s.directory().to_path_buf())
            .ok_or_else(|| AppError::State("core is not initialized".into()))?;
        let bytes = serde_json::to_vec(inbox).map_err(kite_store::StoreError::Json)?;
        kite_store::write_document_bytes(&dir, "notifications", &bytes)?;
        self.notifications_flushed_seq
            .fetch_max(seq, Ordering::Release);
        Ok(())
    }

    async fn flush_notifications_to(
        self: &Arc<Self>,
        target_seq: u64,
        notifications: Arc<Mutex<notifications::NotificationInbox>>,
        store: Arc<Mutex<Option<Store>>>,
    ) -> Result<(), AppError> {
        if self.notifications_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let _async_guard = self.notifications_async_lock.lock().await;
        if self.notifications_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let persister = self.clone();
        core_runtime()?
            .spawn_blocking(move || -> Result<(), AppError> {
                let _write = lock(&persister.notifications_write_lock);
                if persister.notifications_flushed_seq.load(Ordering::Acquire) >= target_seq {
                    return Ok(());
                }
                let seq = persister.notifications_dirty_seq.load(Ordering::SeqCst);
                let dir = lock(&store).as_ref().map(|s| s.directory().to_path_buf());
                let Some(dir) = dir else {
                    return Ok(());
                };
                let bytes = {
                    let guard = lock(&notifications);
                    serde_json::to_vec(&*guard).map_err(kite_store::StoreError::Json)?
                };
                kite_store::write_document_bytes(&dir, "notifications", &bytes)?;
                persister
                    .notifications_flushed_seq
                    .fetch_max(seq, Ordering::Release);
                Ok(())
            })
            .await
            .map_err(|_| AppError::State("notification persistence interrupted".into()))?
    }

    fn mark_hosts_dirty(&self) -> u64 {
        self.hosts_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1
    }

    fn mutate_hosts_sync<R>(
        &self,
        store: &Arc<Mutex<Option<Store>>>,
        f: impl FnOnce(&mut Store) -> Result<R, AppError>,
    ) -> Result<R, AppError> {
        let _write = lock(&self.hosts_write_lock);
        let seq = self.hosts_dirty_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let mut guard = lock(store);
        let store = guard
            .as_mut()
            .ok_or_else(|| AppError::State("core is not initialized".into()))?;
        let result = f(store)?;
        self.hosts_flushed_seq.fetch_max(seq, Ordering::Release);
        Ok(result)
    }

    async fn flush_hosts_to(
        self: &Arc<Self>,
        target_seq: u64,
        store: Arc<Mutex<Option<Store>>>,
    ) -> Result<(), AppError> {
        if self.hosts_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let _async_guard = self.hosts_async_lock.lock().await;
        if self.hosts_flushed_seq.load(Ordering::Acquire) >= target_seq {
            return Ok(());
        }
        let persister = self.clone();
        core_runtime()?
            .spawn_blocking(move || -> Result<(), AppError> {
                let _write = lock(&persister.hosts_write_lock);
                if persister.hosts_flushed_seq.load(Ordering::Acquire) >= target_seq {
                    return Ok(());
                }
                let seq = persister.hosts_dirty_seq.load(Ordering::SeqCst);
                let (dir, bytes) = {
                    let guard = lock(&store);
                    let Some(s) = guard.as_ref() else {
                        return Ok(());
                    };
                    let bytes = serde_json::to_vec_pretty(s.data())
                        .map_err(kite_store::StoreError::Json)?;
                    (s.directory().to_path_buf(), bytes)
                };
                kite_store::write_hosts_bytes(&dir, &bytes)?;
                persister
                    .hosts_flushed_seq
                    .fetch_max(seq, Ordering::Release);
                Ok(())
            })
            .await
            .map_err(|_| AppError::State("host persistence interrupted".into()))?
    }
}

type ArchiveLockMap = Arc<Mutex<BTreeMap<(String, String), Arc<AsyncMutex<()>>>>>;

pub struct AppCore {
    auth: AuthRegistry,
    secrets: Arc<dyn SecretStorage>,
    observer: Arc<dyn Observer>,
    state: Mutex<CoreState>,
    store: Arc<Mutex<Option<Store>>>,
    pending_catalogs: Arc<standalone::PendingCatalogs>,
    persister: Arc<DocumentPersister>,
    workspace_host: Option<String>,
    operations: AsyncMutex<()>,
    desktop_operations: AsyncMutex<()>,
    selection_generation: Arc<AtomicU64>,
    archive_locks: ArchiveLockMap,
    #[cfg(test)]
    desktop_stop_timeout: Mutex<Option<Duration>>,
    connected: Mutex<Option<Arc<Connected>>>,
    connect_job: Mutex<Option<JoinHandle<()>>>,
    recovery_job: Mutex<Option<JoinHandle<()>>>,
    desired_connection: Mutex<Option<String>>,
    connection_intents: Arc<Mutex<BTreeSet<String>>>,
    recovery_attempt: AtomicU64,
    network_available: AtomicBool,
    network_revision: AtomicU64,
    network_wake: Notify,
    workspace_wake: Notify,
    workspace_interest: tokio::sync::watch::Sender<WorkspaceInterest>,
    workspace_view_token: AtomicU64,
    swarm_updates: tokio::sync::watch::Sender<workspace_view::SwarmUpdate>,
    resource_views: Mutex<usize>,
    poll_job: Mutex<Option<JoinHandle<()>>>,
    desktop_job: AsyncMutex<Option<DesktopJob>>,
    pending_pair: Mutex<Option<PendingPair>>,
    media: Mutex<Option<Arc<dyn MediaSink>>>,
    desktop_wanted: AtomicBool,
    generation: AtomicU64,
    desktop_generation: AtomicU64,
    self_weak: std::sync::Weak<AppCore>,
    paused_processes: Arc<Mutex<BTreeMap<String, process::Token>>>,
    consumed_approvals: Mutex<BTreeSet<String>>,
    agent_starts: Mutex<BTreeMap<String, PendingAgentStart>>,
    chat_clients: AsyncMutex<BTreeMap<AgentKey, Arc<ChatClient>>>,
    chat_connecting: Mutex<BTreeMap<AgentKey, ConnectingSlot>>,
    chat_invalidated_epochs: Mutex<BTreeMap<AgentKey, u64>>,
    chat_client_used: Mutex<BTreeMap<AgentKey, u64>>,
    chat_client_clock: AtomicU64,
    chat_failures: Mutex<BTreeMap<AgentKey, Instant>>,
    #[cfg(test)]
    runtime_watcher_hook: Mutex<Option<RuntimeWatcherHook>>,
    #[cfg(test)]
    connect_wait_hook: Mutex<Option<Arc<Notify>>>,
    #[cfg(test)]
    post_observe_hook: Mutex<Option<(Arc<Notify>, Arc<Notify>)>>,
    #[cfg(test)]
    post_snapshot_hook: Mutex<Option<(Arc<Notify>, Arc<Notify>)>>,
    #[cfg(test)]
    watcher_close_exit_hook: Mutex<Option<(Arc<Notify>, Arc<Notify>)>>,
    #[cfg(test)]
    pre_spawn_watcher_hook: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    #[cfg(test)]
    open_before_commit_hook: Mutex<Option<(Arc<Notify>, Arc<Notify>)>>,
    #[cfg(test)]
    sync_after_premise_hook: Mutex<Option<(Arc<Notify>, Arc<Notify>)>>,
    uploads: Mutex<BTreeMap<AgentKey, Vec<Upload>>>,
    skill_drafts: Mutex<BTreeMap<AgentKey, SkillDraft>>,
    session_book: Arc<Mutex<SessionBook>>,
    dirty_histories: Arc<Mutex<BTreeSet<String>>>,
    history_cache_written: Arc<Mutex<BTreeMap<String, Instant>>>,
    notifications: Arc<Mutex<notifications::NotificationInbox>>,
    unread_notifications: Arc<AtomicU32>,
    viewing_conversation: Arc<Mutex<Option<(String, String)>>>,
    notification_job: Mutex<Option<JoinHandle<()>>>,
    notification_sync_wake: Notify,
    notification_ready: Arc<AtomicBool>,
    clipboard_mirrors: Mutex<BTreeMap<String, clipboard::Mirror>>,
    clipboard_operations: AsyncMutex<()>,
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}
fn core_runtime() -> Result<&'static Runtime, AppError> {
    static RUNTIME: OnceLock<Result<Runtime, std::io::Error>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(4)
                .thread_name("kite-core")
                .enable_all()
                .build()
        })
        .as_ref()
        .map_err(|_| AppError::State("runtime initialization failed".into()))
}
async fn dispatch<T: Send + 'static>(
    future: impl Future<Output = Result<T, AppError>> + Send + 'static,
) -> Result<T, AppError> {
    core_runtime()?
        .spawn(future)
        .await
        .map_err(|_| AppError::State("core command interrupted".into()))?
}
fn spawn_background(future: impl Future<Output = ()> + Send + 'static) {
    if let Ok(runtime) = core_runtime() {
        runtime.spawn(future);
    }
}

impl AppCore {
    async fn fetch_agents(&self, c: &Connected) -> Result<Vec<Agent>, AppError> {
        self.fetch_agents_inner(c, true).await
    }

    fn workspace_agents(
        &self,
        connection: &Connected,
        inventory: &serde_json::Value,
    ) -> Result<Vec<Agent>, AppError> {
        let scan = providers::parse_pushed_scan(inventory)?;
        let mut agents: Vec<Agent> = serde_json::from_value(inventory["terminal"].clone())
            .map_err(|error| AppError::State(error.to_string()))?;
        agents.retain(|agent| !agent.agent.as_deref().is_some_and(providers::harness_owner));
        {
            let mut cache = lock(&connection.provider_scan);
            cache.invalidate();
            let revision = cache.generation;
            cache.finish_scan(revision, Instant::now(), scan.agents.clone());
        }
        if self.snapshot().providers != scan.providers {
            self.update(|s| s.providers = scan.providers);
        }
        agents.extend(scan.agents);
        Ok(agents)
    }

    async fn fetch_agents_inner(
        &self,
        c: &Connected,
        force_provider_scan: bool,
    ) -> Result<Vec<Agent>, AppError> {
        let (started_generation, last_scan, cached_harness_agents) = {
            let guard = lock(&c.provider_scan);
            (
                guard.generation,
                guard.last_scan,
                guard.harness_agents.clone(),
            )
        };
        let has_pending_starts = !lock(&self.agent_starts).is_empty();
        let has_active_harness_session = self
            .snapshot()
            .sessions
            .iter()
            .any(|s| !s.archived && providers::harness_owner(&s.provider));
        let run_provider_scan = should_scan_providers(
            force_provider_scan,
            last_scan,
            Instant::now(),
            !cached_harness_agents.is_empty(),
            has_pending_starts,
            has_active_harness_session,
            PROVIDER_SCAN_INTERVAL,
        );
        let (agents, harness_agents) = if run_provider_scan {
            let (agents, scan) = tokio::join!(c.terminal.agents(), providers::scan(&c.ssh));
            let agents = agents?;
            let scan = scan?;
            {
                let mut guard = lock(&c.provider_scan);
                guard.finish_scan(started_generation, Instant::now(), scan.agents.clone());
            }
            if self.generation.load(Ordering::SeqCst) == c.generation
                && self.snapshot().providers != scan.providers
            {
                self.update(|s| s.providers = scan.providers);
            }
            (agents, scan.agents)
        } else {
            (c.terminal.agents().await?, cached_harness_agents)
        };
        let mut agents = agents;
        // Discover Kite-managed harnesses through their owner inventory.
        agents.retain(|agent| !agent.agent.as_deref().is_some_and(providers::harness_owner));
        agents.extend(harness_agents);
        Ok(agents)
    }

    pub fn new(secrets: Arc<dyn SecretStorage>, observer: Arc<dyn Observer>) -> Arc<Self> {
        Self::with_auth(secrets, observer, AuthRegistry::default())
    }

    pub fn with_auth(
        secrets: Arc<dyn SecretStorage>,
        observer: Arc<dyn Observer>,
        auth: AuthRegistry,
    ) -> Arc<Self> {
        Self::build(auth, secrets, observer, None, None)
    }

    fn workspace(base: &Self, host: String, observer: Arc<dyn Observer>) -> Arc<Self> {
        let core = Self::build(
            base.auth.clone(),
            base.secrets.clone(),
            observer,
            Some(base),
            Some(host),
        );
        core.restore_session_cache();
        core
    }

    fn build(
        auth: AuthRegistry,
        secrets: Arc<dyn SecretStorage>,
        observer: Arc<dyn Observer>,
        base: Option<&Self>,
        host: Option<String>,
    ) -> Arc<Self> {
        let state = if let Some(base) = base {
            let base = base.snapshot();
            Snapshot {
                initialized: base.initialized,
                key: base.key,
                device_id: base.device_id,
                hosts: base.hosts,
                selected_host: host.clone(),
                session_sort: base.session_sort,
                notification_problem: base.notification_problem,
                ..Snapshot::default()
            }
        } else {
            Snapshot::default()
        };
        Arc::new_cyclic(|weak| Self {
            self_weak: weak.clone(),
            auth,
            secrets,
            observer,
            state: Mutex::new(CoreState {
                snapshot: state,
                ..CoreState::default()
            }),
            store: base.map(|b| b.store.clone()).unwrap_or_default(),
            pending_catalogs: base.map(|b| b.pending_catalogs.clone()).unwrap_or_default(),
            persister: base.map(|b| b.persister.clone()).unwrap_or_default(),
            workspace_host: host,
            operations: AsyncMutex::new(()),
            desktop_operations: AsyncMutex::new(()),
            selection_generation: base
                .map(|b| b.selection_generation.clone())
                .unwrap_or_default(),
            archive_locks: base.map(|b| b.archive_locks.clone()).unwrap_or_default(),
            #[cfg(test)]
            desktop_stop_timeout: Mutex::new(None),
            connected: Mutex::new(None),
            connect_job: Mutex::new(None),
            recovery_job: Mutex::new(None),
            desired_connection: Mutex::new(None),
            connection_intents: base
                .map(|b| b.connection_intents.clone())
                .unwrap_or_default(),
            recovery_attempt: AtomicU64::new(0),
            network_available: AtomicBool::new(true),
            network_revision: AtomicU64::new(0),
            network_wake: Notify::new(),
            workspace_wake: Notify::new(),
            workspace_interest: tokio::sync::watch::Sender::new(WorkspaceInterest::default()),
            workspace_view_token: AtomicU64::new(1),
            swarm_updates: tokio::sync::watch::Sender::new(None),
            resource_views: Mutex::new(0),
            poll_job: Mutex::new(None),
            desktop_job: AsyncMutex::new(None),
            pending_pair: Mutex::new(None),
            media: Mutex::new(None),
            desktop_wanted: AtomicBool::new(false),
            generation: AtomicU64::new(0),
            desktop_generation: AtomicU64::new(0),
            paused_processes: base.map(|b| b.paused_processes.clone()).unwrap_or_default(),
            consumed_approvals: Mutex::new(BTreeSet::new()),
            agent_starts: Mutex::new(BTreeMap::new()),
            chat_clients: AsyncMutex::new(BTreeMap::new()),
            chat_connecting: Mutex::new(BTreeMap::new()),
            chat_invalidated_epochs: Mutex::new(BTreeMap::new()),
            chat_client_used: Mutex::new(BTreeMap::new()),
            chat_client_clock: AtomicU64::new(0),
            chat_failures: Mutex::new(BTreeMap::new()),
            #[cfg(test)]
            runtime_watcher_hook: Mutex::new(None),
            #[cfg(test)]
            connect_wait_hook: Mutex::new(None),
            #[cfg(test)]
            post_observe_hook: Mutex::new(None),
            #[cfg(test)]
            post_snapshot_hook: Mutex::new(None),
            #[cfg(test)]
            watcher_close_exit_hook: Mutex::new(None),
            #[cfg(test)]
            pre_spawn_watcher_hook: Mutex::new(None),
            #[cfg(test)]
            open_before_commit_hook: Mutex::new(None),
            #[cfg(test)]
            sync_after_premise_hook: Mutex::new(None),
            uploads: Mutex::new(BTreeMap::new()),
            skill_drafts: Mutex::new(BTreeMap::new()),
            session_book: base.map(|b| b.session_book.clone()).unwrap_or_default(),
            dirty_histories: base.map(|b| b.dirty_histories.clone()).unwrap_or_default(),
            history_cache_written: base
                .map(|b| b.history_cache_written.clone())
                .unwrap_or_default(),
            notifications: base.map(|b| b.notifications.clone()).unwrap_or_default(),
            unread_notifications: base
                .map(|b| b.unread_notifications.clone())
                .unwrap_or_default(),
            viewing_conversation: base
                .map(|b| b.viewing_conversation.clone())
                .unwrap_or_default(),
            notification_job: Mutex::new(None),
            notification_sync_wake: Notify::new(),
            notification_ready: base
                .map(|b| b.notification_ready.clone())
                .unwrap_or_default(),
            clipboard_mirrors: Mutex::new(BTreeMap::new()),
            clipboard_operations: AsyncMutex::new(()),
        })
    }
    pub fn snapshot(&self) -> Snapshot {
        lock(&self.state).snapshot.clone()
    }
    fn update(&self, f: impl FnOnce(&mut Snapshot)) {
        self.update_state(|state| f(&mut state.snapshot));
    }
    fn report(&self, error: &AppError) {
        self.update(|s| s.failure = Some(describe(error)));
    }
    fn sync_store(&self) {
        let data = lock(&self.store).as_ref().map(|s| s.data().clone());
        if let Some(d) = data {
            self.update(|s| {
                s.device_id = d.device_id;
                s.hosts = d.hosts;
                s.selected_host = self.workspace_host.clone().or(d.selected_host);
            });
        }
    }
    fn host(&self, id: &str) -> Result<Host, AppError> {
        lock(&self.store)
            .as_ref()
            .and_then(|s| s.data().hosts.iter().find(|h| h.id == id).cloned())
            .ok_or_else(|| AppError::State("unknown host".into()))
    }
    fn connection(&self) -> Result<Arc<Connected>, AppError> {
        lock(&self.connected)
            .as_ref()
            .filter(|c| !c.ssh.is_closed())
            .cloned()
            .ok_or_else(|| AppError::State("not connected".into()))
    }

    pub async fn initialize(
        self: &Arc<Self>,
        directory: PathBuf,
        device_name: String,
        legacy: LegacyImport,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            if core.snapshot().initialized {
                return Ok(());
            }
            let result = (|| {
                let mut store = Store::open(&directory)?;
                *lock(&core.paused_processes) =
                    store.read_document("paused-processes")?.unwrap_or_default();
                let book: SessionBook = store.read_document("sessions")?.unwrap_or_default();
                if !store.data().completed_imports.contains(&legacy.source) {
                    for (_, key) in &legacy.trusted_keys {
                        kite_ssh::fingerprint_of(key)?;
                    }
                }
                store.import_legacy(&legacy.source, legacy.host, &legacy.trusted_keys)?;
                let saved_hosts: BTreeSet<String> =
                    store.data().hosts.iter().map(|h| h.id.clone()).collect();
                match store.read_document::<notifications::NotificationInbox>("notifications") {
                    Ok(notices) if notices.as_ref().is_none_or(|inbox| inbox.valid()) => {
                        let mut inbox = notices.unwrap_or_default();
                        if inbox.reconcile(&saved_hosts, &book, None) {
                            store.write_document("notifications", &inbox)?;
                        }
                        let unread = book.listable_unread_total(&saved_hosts, &inbox);
                        *lock(&core.notifications) = inbox;
                        core.unread_notifications.store(unread, Ordering::SeqCst);
                        core.notification_ready.store(true, Ordering::SeqCst);
                    }
                    _ => core.update(|s| {
                        s.notification_problem = Some(
                            "Notification storage unavailable; existing file preserved. Chat remains available."
                                .into(),
                        )
                    }),
                }
                // One-shot migration: retain every old cache before removing its inline copy.
                for (key, cache) in &book.histories {
                    store.write_document(&ConversationKey::cache_document_of(key), cache)?;
                }
                if !book.histories.is_empty() {
                    store.write_document("sessions", &book)?;
                }
                *lock(&core.session_book) = book;
                let key = match core.secrets.read("ssh-ed25519").map_err(AppError::State)? {
                    Some(bytes) => {
                        kite_ssh::describe_private_key(std::str::from_utf8(&bytes).map_err(
                            |_| AppError::State("invalid stored SSH key encoding".into()),
                        )?)?
                    }
                    None => {
                        let key = kite_ssh::generate_ed25519(&device_name)?;
                        core.secrets
                            .write("ssh-ed25519", key.private_key_openssh.as_bytes())
                            .map_err(AppError::State)?;
                        key
                    }
                };
                if store.data().device_id.is_empty() {
                    let mut next = store.data().clone();
                    next.device_id = new_device_id()?;
                    store.commit(next)?;
                }
                let intent = match store.read_document::<recovery::ConnectionIntent>("connection-intent") {
                    Ok(Some(intent)) => intent,
                    Ok(None) => {
                        // Existing clients automatically opened their selected host on launch.
                        let intent = recovery::ConnectionIntent { host_id: store.data().selected_host.clone() };
                        store.write_document("connection-intent", &intent)?;
                        intent
                    }
                    Err(error) => { log::warn!("connection intent unavailable: {error}"); recovery::ConnectionIntent::default() }
                };
                *lock(&core.desired_connection) = intent.host_id;
                *lock(&core.store) = Some(store);
                core.sync_store();
                core.restore_session_cache();
                core.update(|s| {
                    s.initialized = true;
                    s.key = Some(DeviceKey {
                        public_key: key.public_key_openssh,
                        fingerprint: key.fingerprint,
                    });
                    s.failure = None;
                });
                Ok(())
            })();
            if let Err(e) = &result {
                core.report(e);
            }
            result
        })
        .await
    }

    pub async fn save_host(self: &Arc<Self>, mut host: Host) -> Result<String, AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            host.host = host.host.trim().into();
            host.username = host.username.trim().into();
            host.terminal_path = host
                .terminal_path
                .map(|p| p.trim().to_owned())
                .filter(|p| !p.is_empty());
            host.stream_host = host
                .stream_host
                .map(|p| p.trim().to_owned())
                .filter(|p| !p.is_empty());
            if host.host.is_empty()
                || host.username.is_empty()
                || host.port == 0
                || !(6..=65514).contains(&host.sunshine_port)
                || host.host.contains(['\r', '\n', '\0'])
            {
                return Err(AppError::State("invalid host configuration".into()));
            }
            if host.id.is_empty() {
                host.id = format!("host-{}", new_device_id()?);
            }
            let id = host.id.clone();
            let edits_active = lock(&core.connected)
                .as_ref()
                .is_some_and(|c| c.host.id == id && c.host != host)
                || (lock(&core.desired_connection).as_ref() == Some(&id)
                    && core.host(&id).is_ok_and(|old| old != host));
            if edits_active {
                core.set_connection_intent(None)?;
                core.disconnect_inner(true).await?;
            }
            core.persister.mutate_hosts_sync(&core.store, |store| {
                let mut next = store.data().clone();
                if let Some(old) = next.hosts.iter_mut().find(|h| h.id == id) {
                    *old = host;
                } else {
                    next.hosts.push(host);
                }
                if next.selected_host.is_none() {
                    next.selected_host = Some(id.clone());
                }
                store.commit(next)?;
                Ok(())
            })?;
            core.sync_store();
            Ok(id)
        })
        .await
    }

    pub async fn connect(self: &Arc<Self>, host_id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let host = core.host(&host_id)?;
            core.set_connection_intent(Some(host_id))?;
            core.recovery_attempt.store(0, Ordering::SeqCst);
            core.begin_connection(host, false).await
        })
        .await
    }

    async fn begin_connection(
        self: &Arc<Self>,
        host: Host,
        automatic: bool,
    ) -> Result<(), AppError> {
        let core = self;
        if core.workspace_host.is_none() {
            core.persister.mutate_hosts_sync(&core.store, |store| {
                let mut next = store.data().clone();
                next.selected_host = Some(host.id.clone());
                store.commit(next)?;
                Ok(())
            })?;
        }
        core.generation.fetch_add(1, Ordering::SeqCst);
        core.update(|s| {
            s.connection = if automatic {
                ConnectionPhase::Reconnecting
            } else {
                ConnectionPhase::Connecting
            };
            s.connection_step = ConnectionStep::Ssh;
            s.selected_host = Some(host.id.clone());
            s.failure = None;
            s.host_resources = None;
            s.resources_observed_at = None;
            s.pending_key = None;
        });
        core.disconnect_inner_mode(false, automatic).await?;
        let generation = core.generation.fetch_add(1, Ordering::SeqCst) + 1;
        core.update(|s| {
            s.connection = if automatic {
                ConnectionPhase::Reconnecting
            } else {
                ConnectionPhase::Connecting
            };
            s.connection_step = ConnectionStep::Ssh;
            s.selected_host = Some(host.id.clone());
            s.failure = None;
            s.pending_key = None;
        });
        let task_core = core.clone();
        let task = tokio::spawn(async move {
            task_core.connect_flow(host, generation, automatic).await;
        });
        *lock(&core.connect_job) = Some(task);
        Ok(())
    }

    async fn connect_flow(self: Arc<Self>, host: Host, generation: u64, automatic: bool) {
        let result = self.open_connection(&host, generation).await;
        if self.generation.load(Ordering::SeqCst) != generation {
            if let Ok(c) = result {
                let _ = c.ssh.close().await;
            }
            return;
        }
        match result {
            Ok(connection) => {
                let connection = Arc::new(connection);
                self.start_notification_sync(connection.clone(), generation);
                *lock(&self.connected) = Some(connection.clone());
                self.remember_machine(&connection.host.id, connection.machine.as_deref());
                self.update_state(|state| {
                    state.live.reset_sync_for_reconnect();
                    let s = &mut state.snapshot;
                    s.connection_step = ConnectionStep::Agent;
                    s.pending_key = None;
                    s.failure = None;
                    s.terminal_backend = connection.terminal.kind();
                    s.terminal_version = connection.version.clone();
                    s.terminal_path = connection.path.clone();
                    s.capability = connection.capability.clone();
                    s.host_key_fingerprint = Some(connection.ssh.host_key_fingerprint());
                    s.machine = connection.machine.clone().or_else(|| s.machine.clone());
                });
                // Transport recovery only observes the existing owners. It never starts or resumes work.
                let mut catalog_cache = CatalogCache::default();
                let prepared = if automatic {
                    self.fetch_agents(&connection).await
                } else {
                    self.prepare_agent(&connection, &mut catalog_cache).await
                };
                let preferred = prepared.as_ref().ok().map(|agents| {
                    self.preferred_conversation_with_premise(&connection.host.id, agents)
                });
                if self.generation.load(Ordering::SeqCst) != generation {
                    return;
                }
                match (&prepared, preferred) {
                    (Ok(agents), Some((premise, preferred))) => {
                        self.commit_selection_if_premise(
                            &premise,
                            preferred,
                            None,
                            |state, _applied| {
                                let s = &mut state.snapshot;
                                s.connection = ConnectionPhase::Connected;
                                s.failure = None;
                                s.agents = agents.clone();
                                s.connection_step =
                                    if agents.first().is_some_and(|a| a.launch_pending) {
                                        ConnectionStep::Agent
                                    } else {
                                        ConnectionStep::Ready
                                    };
                            },
                        );
                    }
                    _ => self.update(|s| s.connection = ConnectionPhase::Connected),
                }
                self.recovery_attempt.store(0, Ordering::SeqCst);
                let initial_agents = match prepared {
                    Ok(agents) => {
                        self.ensure_history_source(generation);
                        if automatic && self.desktop_wanted.load(Ordering::SeqCst) {
                            self.resume_desktop_watch_only(connection.clone(), generation)
                                .await;
                        }
                        Some(agents)
                    }
                    Err(e) => {
                        self.update(|s| {
                            s.failure = Some(Failure {
                                code: FailureCode::AgentStart,
                                details: e.to_string(),
                                username: connection.host.username.clone(),
                                trusted: String::new(),
                                presented: String::new(),
                            })
                        });
                        None
                    }
                };
                let core = self.clone();
                let task = tokio::spawn(async move {
                    core.poll_connection(connection, generation, initial_agents, catalog_cache)
                        .await;
                });
                *lock(&self.poll_job) = Some(task);
            }
            Err(AppError::Ssh(SshError::UnknownHostKey {
                fingerprint,
                public_key,
            })) => {
                self.desktop_wanted.store(false, Ordering::SeqCst);
                if let Some(media) = lock(&self.media).take() {
                    media.set_takeover(false);
                }
                self.update(|s| {
                    s.connection = ConnectionPhase::AwaitingTrust;
                    s.pending_key = Some(HostKeyPrompt {
                        host_id: host.id.clone(),
                        address: host.address(),
                        fingerprint,
                        public_key,
                    });
                });
            }
            Err(error) => {
                self.report(&error);
                if recovery::retryable(&error) {
                    self.schedule_recovery(&host.id, generation);
                } else {
                    self.desktop_wanted.store(false, Ordering::SeqCst);
                    if let Some(media) = lock(&self.media).take() {
                        media.set_takeover(false);
                    }
                    if let Err(error) = self.set_connection_intent(None) {
                        self.report(&error);
                    }
                    self.update(|s| s.connection = ConnectionPhase::Failed);
                }
            }
        }
    }
    async fn open_connection(&self, host: &Host, generation: u64) -> Result<Connected, AppError> {
        let bytes = self
            .secrets
            .read("ssh-ed25519")
            .map_err(AppError::State)?
            .ok_or_else(|| AppError::State("device key is unavailable".into()))?;
        let private = std::str::from_utf8(&bytes)
            .map_err(|_| AppError::State("invalid device key encoding".into()))?;
        let trusted = lock(&self.store)
            .as_ref()
            .and_then(|s| s.data().trusted_keys.get(&host.address()).cloned());
        let ssh = Arc::new(
            Session::connect_with_auth(
                &Target {
                    host: host.host.clone(),
                    port: host.port,
                    username: host.username.clone(),
                },
                &self.auth,
                private,
                trusted.as_deref(),
            )
            .await?,
        );
        if self.generation.load(Ordering::SeqCst) == generation {
            self.update(|s| s.connection_step = ConnectionStep::TerminalDiscovery);
        }
        let node = composer::require_node(&ssh).await?;
        let host = configured_host(host, &node)?;
        let terminal_disabled = is_terminal_disabled(&node);
        let checked = if terminal_disabled {
            kite_terminal::TerminalBackendCheck::none()
        } else {
            check_terminal_backend(&ssh, host.terminal_path.as_deref()).await?
        };
        let (terminal, version, path, capability) = match checked.kind {
            TerminalBackendKind::HerdrCore => {
                if self.generation.load(Ordering::SeqCst) == generation {
                    self.update(|s| s.connection_step = ConnectionStep::TerminalApi);
                }
                let path = checked
                    .binary_path
                    .ok_or_else(|| AppError::State("missing herdr-core binary path".into()))?;
                let bridge = Arc::new(TerminalApi::new(ssh.clone(), &path));
                (
                    TerminalClient::HerdrCore(bridge),
                    checked.version,
                    Some(path),
                    checked.capability,
                )
            }
            TerminalBackendKind::None => (TerminalClient::None, None, None, None),
        };
        Ok(Connected {
            machine: node["machine"]
                .as_str()
                .filter(|name| !name.is_empty() && name.len() <= 128)
                .map(str::to_owned),
            generation,
            host: host.clone(),
            ssh,
            terminal,
            version,
            path,
            capability,
            provider_scan: Mutex::new(ProviderScanState::default()),
        })
    }
    async fn prepare_agent(
        &self,
        c: &Connected,
        catalog_cache: &mut CatalogCache,
    ) -> Result<Vec<Agent>, AppError> {
        let mut agents = self.fetch_agents(c).await?;
        let repository = kite_agent::sessions::Repository::new(&c.ssh);
        let catalog = repository.observe_cached(&agents, catalog_cache).await?;
        self.install_catalog(&c.host.id, &catalog)?;
        if agents.is_empty() {
            let agent = if catalog.sessions.is_empty() {
                let available = self.snapshot().providers;
                let Some(provider) = available
                    .iter()
                    .find(|p| p.id == "codex")
                    .or_else(|| available.iter().find(|p| p.managed_chat))
                    .or_else(|| available.first())
                else {
                    return Ok(agents);
                };
                let id = format!("{}{}", new_device_id()?, new_device_id()?);
                let opened = repository
                    .create_and_open(
                        id.clone(),
                        provider.id.clone(),
                        String::new(),
                        None,
                        None,
                        c.terminal_path_arg(),
                    )
                    .await?;
                let installed = if opened.record.id == id {
                    self.install_opened_record(
                        &c.host.id,
                        &opened.record,
                        Some(opened.revision),
                        true,
                    )?
                    .is_some()
                } else {
                    false
                };
                if !installed {
                    let refreshed = repository.read().await?;
                    self.install_catalog(&c.host.id, &refreshed)?;
                }
                Some(opened.agent)
            } else {
                self.prepare_session_agent(c, &agents, catalog_cache)
                    .await?
            };
            if let Some(agent) = agent {
                if agent.launch_pending {
                    lock(&self.agent_starts).insert(
                        agent.terminal_id.clone(),
                        PendingAgentStart {
                            pane: agent.pane_id.clone(),
                            workspace: agent.workspace_id.clone(),
                            since: Instant::now(),
                            conversation: None,
                        },
                    );
                }
                agents = self.fetch_agents(c).await?;
                if !agents.iter().any(|a| a.terminal_id == agent.terminal_id) {
                    agents.push(agent);
                }
            }
        }
        agents.sort_by_key(|a| {
            (
                a.name.as_deref() != Some("kite"),
                a.agent_status != "blocked",
            )
        });
        Ok(agents)
    }

    pub async fn ensure_agent(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            core.update(|s| {
                s.connection_step = ConnectionStep::Agent;
                s.failure = None;
            });
            match core.prepare_agent(&c, &mut CatalogCache::default()).await {
                Ok(agents) => {
                    let (premise, preferred) =
                        core.preferred_conversation_with_premise(&c.host.id, &agents);
                    core.commit_selection_if_premise(
                        &premise,
                        preferred,
                        None,
                        |state, _applied| {
                            let s = &mut state.snapshot;
                            s.agents = agents;
                            s.connection_step =
                                if s.agents.first().is_some_and(|a| a.launch_pending) {
                                    ConnectionStep::Agent
                                } else {
                                    ConnectionStep::Ready
                                };
                        },
                    );
                }
                Err(error) => {
                    core.update(|s| {
                        s.failure = Some(Failure {
                            code: FailureCode::AgentStart,
                            details: error.to_string(),
                            username: c.host.username.clone(),
                            trusted: String::new(),
                            presented: String::new(),
                        })
                    });
                    return Err(error);
                }
            }
            Ok(())
        })
        .await
    }

    fn catalog_subscription(&self, connection: &Connected, cache: &CatalogCache) -> CatalogWatch {
        CatalogWatch::start_workspace(
            connection.ssh.clone(),
            cache,
            connection.terminal_path_arg(),
            self.workspace_interest.subscribe(),
        )
    }

    async fn poll_connection(
        self: Arc<Self>,
        connection: Arc<Connected>,
        generation: u64,
        mut initial_agents: Option<Vec<Agent>>,
        mut catalog_cache: CatalogCache,
    ) {
        let mut network_revision = self.network_revision.load(Ordering::SeqCst).wrapping_sub(1);
        let mut subscription = Some(self.catalog_subscription(&connection, &catalog_cache));
        let mut workspace = WorkspaceSnapshot::default();
        let mut selection_changed = false;
        let new_value = |next: &Option<Arc<serde_json::Value>>,
                         current: &Option<Arc<serde_json::Value>>| {
            next.as_ref()
                .filter(|next| current.as_ref().is_none_or(|old| !Arc::ptr_eq(next, old)))
                .cloned()
        };
        let mut restart_at = Instant::now();
        let mut synced_agents = None;
        loop {
            if self.generation.load(Ordering::SeqCst) != generation {
                return;
            }
            let network_changed = self.network_revision.load(Ordering::SeqCst) != network_revision;
            let unreachable = if network_changed {
                network_revision = self.network_revision.load(Ordering::SeqCst);
                if initial_agents.is_none() {
                    connection.invalidate_provider_scan();
                }
                !self.network_available.load(Ordering::SeqCst)
                    || !recovery::probe(&connection.ssh).await
            } else {
                false
            };
            if self.generation.load(Ordering::SeqCst) != generation {
                return;
            }
            if connection.ssh.is_closed() || unreachable {
                self.update(|s| {
                    s.connection = ConnectionPhase::Reconnecting;
                    s.failure = Some(Failure {
                        code: FailureCode::Connection,
                        details: "SSH connection closed".into(),
                        username: String::new(),
                        trusted: String::new(),
                        presented: String::new(),
                    });
                    if s.desktop.phase != DesktopPhase::Idle {
                        s.desktop.phase = DesktopPhase::Failed;
                        s.desktop.pin = None;
                        s.desktop.takeover = false;
                    }
                });
                if let Some(media) = lock(&self.media).as_ref() {
                    media.set_takeover(false);
                }
                if let Some(job) = self.desktop_job.lock().await.as_ref() {
                    let _ = job.cancel.send(true);
                }
                self.schedule_recovery(&connection.host.id, generation);
                return;
            }
            if subscription.as_ref().is_some_and(CatalogWatch::stopped) {
                subscription = None;
                restart_at = Instant::now() + Duration::from_secs(2);
            }
            let observed = subscription
                .as_mut()
                .map(CatalogWatch::workspace)
                .unwrap_or_default();
            let inventory = new_value(&observed.inventory, &workspace.inventory);
            let agents = if let Some(inventory) = &inventory {
                initial_agents = None;
                Some(self.workspace_agents(&connection, inventory))
            } else {
                initial_agents.take().map(Ok)
            };
            if let Some(agents) = agents {
                match agents {
                    Ok(mut agents) => {
                        let mut failed_starts = Vec::new();
                        {
                            let mut starts = lock(&self.agent_starts);
                            starts.retain(|id, pending| {
                                if let Some(agent) = agents.iter().find(|a| &a.terminal_id == id) {
                                    if agent.interactive_ready {
                                        return false;
                                    }
                                    if agent.launch_pending
                                        || pending.since.elapsed() < Duration::from_secs(35)
                                    {
                                        return true;
                                    }
                                }
                                if pending.since.elapsed() < Duration::from_secs(5) {
                                    return true;
                                }
                                failed_starts.push((
                                    id.clone(),
                                    pending.conversation.clone(),
                                    pending.workspace.clone(),
                                    pending.pane.clone(),
                                ));
                                false
                            });
                        }
                        for (terminal, conversation, workspace, pane) in failed_starts {
                            let output = connection
                                .terminal
                                .read_agent(&pane)
                                .await
                                .unwrap_or_default();
                            if self.generation.load(Ordering::SeqCst) == generation {
                                self.update_state(|state| {
                                let selected = match conversation.as_ref() {
                                    Some(target) => state.selected.as_ref() == Some(target),
                                    None => state.selected.is_none()
                                        || state.snapshot.selected_agent.as_deref() == Some(terminal.as_str()),
                                };
                                if selected {
                                    state.snapshot.failure = Some(Failure {
                                        code: FailureCode::AgentStart,
                                        details: format!("Agent did not become ready in {workspace} ({pane}).\n{output}"),
                                        username: connection.host.username.clone(), trusted: String::new(), presented: String::new(),
                                    });
                                }
                            });
                            }
                        }
                        agents.sort_by_key(|a| {
                            (
                                a.name.as_deref() != Some("kite"),
                                a.agent_status != "blocked",
                            )
                        });
                        if self.generation.load(Ordering::SeqCst) != generation {
                            return;
                        }
                        if self.snapshot().connection_step == ConnectionStep::Agent
                            && agents.iter().any(|a| !a.launch_pending)
                        {
                            self.update(|s| s.connection_step = ConnectionStep::Ready);
                        }
                        let (premise, current) = self.selection_premise_with_snapshot();
                        if current.agents != agents {
                            // A command in flight or explicit user selection owns the selection.
                            let selection_guard = self.operations.try_lock().ok();
                            if selection_guard.is_some()
                                && !agents.iter().any(|a| {
                                    Some(&a.terminal_id) == current.selected_agent.as_ref()
                                })
                            {
                                let (pref_premise, preferred) = self
                                    .preferred_conversation_with_premise(
                                        &connection.host.id,
                                        &agents,
                                    );
                                if pref_premise == premise {
                                    self.commit_selection_if_premise(
                                        &premise,
                                        preferred,
                                        None,
                                        |state, _applied| state.snapshot.agents = agents,
                                    );
                                } else {
                                    self.update(|s| s.agents = agents);
                                }
                            } else {
                                self.update(|s| s.agents = agents);
                            }
                        }
                    }
                    Err(e) => {
                        if self.generation.load(Ordering::SeqCst) == generation {
                            self.report(&e);
                        }
                    }
                }
            }
            let agents = self.snapshot().agents;
            let agents_changed = synced_agents.as_ref() != Some(&agents);
            let refresh = if let Some(stream) = &mut subscription {
                if (stream.changed() || agents_changed)
                    && let Some(catalog) = stream.latest()
                {
                    catalog_cache.use_pushed(catalog);
                    true
                } else {
                    false
                }
            } else {
                false
            };
            if refresh {
                match self
                    .sync_sessions(&connection, &agents, generation, &mut catalog_cache)
                    .await
                {
                    Ok(()) => {
                        synced_agents = Some(agents.clone());
                    }
                    Err(error) => {
                        synced_agents = None;
                        self.report(&error);
                    }
                }
            }
            if subscription.is_none() && Instant::now() >= restart_at {
                subscription = Some(self.catalog_subscription(&connection, &catalog_cache));
            }
            let refresh_selection = self.observer.history_visible()
                && (selection_changed || refresh || inventory.is_some() || network_changed);
            if refresh_selection
                && let Err(error) = self.refresh_selected(&connection, generation, true).await
            {
                self.report(&error);
            }
            self.publish_history_interest();
            if let Some(facts) = &observed.facts
                && (new_value(&observed.facts, &workspace.facts).is_some()
                    || refresh
                    || inventory.is_some())
            {
                self.apply_session_activity(&connection, generation, Some(facts))
                    .await;
            }
            if (new_value(&observed.history, &workspace.history).is_some()
                || observed.history.is_none() && workspace.history.is_some())
                && self.observer.history_visible()
                && let Some(key) = self.selected()
            {
                let next = observed
                    .history
                    .as_ref()
                    .and_then(|value| value.get(&key.conversation));
                let previous = workspace
                    .history
                    .as_ref()
                    .and_then(|value| value.get(&key.conversation));
                if next != previous {
                    let notice = next
                        .and_then(|value| serde_json::from_value(value.clone()).ok())
                        .map(Arc::new);
                    self.update_live(&key, |live| {
                        live.history_notice = notice;
                        live.history_wake.notify_one();
                    });
                }
            }
            if new_value(&observed.notifications, &workspace.notifications).is_some() {
                self.notification_sync_wake.notify_one();
            }
            for (next, current, summary) in [
                (&observed.admission, &workspace.admission, true),
                (&observed.resources, &workspace.resources, false),
            ] {
                if let Some(profile) = new_value(next, current) {
                    let profile = if profile.is_null() {
                        Ok(crate::resources::HostResources {
                            problem: Some("host resource sample unavailable".into()),
                            ..Default::default()
                        })
                    } else {
                        serde_json::from_value(profile.as_ref().clone())
                    };
                    if let Ok(profile) = profile {
                        self.install_resources(&connection.host.id, generation, profile, summary);
                    }
                }
            }
            if let Some(terminal) = new_value(&observed.terminal, &workspace.terminal) {
                self.apply_terminal_push(&connection, &terminal);
            }
            if let Some(swarm) = new_value(&observed.swarm, &workspace.swarm) {
                self.apply_swarm_push(&connection, &swarm);
            }
            workspace = observed;
            selection_changed = tokio::select! {
                _ = async {
                    if let Some(stream) = &mut subscription {
                        stream.notified().await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                } => false,
                _ = tokio::time::sleep_until(restart_at.into()), if subscription.is_none() => false,
                _ = self.network_wake.notified() => false,
                _ = self.workspace_wake.notified() => true,
            };
        }
    }

    /// Read the selected conversation's sources: its live agent, or its saved history.
    async fn refresh_selected(
        &self,
        c: &Connected,
        generation: u64,
        record: bool,
    ) -> Result<(), AppError> {
        let Some(key) = self.selected() else {
            return Ok(());
        };
        self.ensure_history_source(generation);
        if let Some(agent) = self
            .read_live(&key, |live| live.active_agent().cloned())
            .flatten()
        {
            self.refresh_agent(c, &key, &agent.terminal, generation)
                .await;
            if record {
                self.record_history(c, &key).await?;
            }
        }
        Ok(())
    }

    async fn refresh_agent(
        &self,
        c: &Connected,
        key: &ConversationKey,
        selected: &str,
        generation: u64,
    ) {
        let Some(agent) = self
            .snapshot()
            .agents
            .iter()
            .find(|a| a.terminal_id == selected)
            .cloned()
        else {
            return;
        };
        if agent.agent.as_deref() == Some("codex")
            && agent.agent_session.is_none()
            && !agent.launch_pending
            && c.terminal.kind() != TerminalBackendKind::None
        {
            let _ = c
                .ssh
                .exec(
                    &composer::helper_command(&format!(
                        "bind --pane {} --terminal-path {}",
                        composer::quote(&agent.pane_id),
                        composer::quote(c.terminal_path_arg())
                    )),
                    &[],
                )
                .await;
        }
        self.refresh_composer(c, key, &agent, generation).await;
        let client = self
            .chat_clients
            .lock()
            .await
            .get(&AgentKey::new(&c.host.id, &agent))
            .cloned();
        let provider = agent
            .agent_session
            .as_ref()
            .map(|s| s.agent.as_str())
            .or(agent.agent.as_deref())
            .unwrap_or_default();
        let text = if agent.agent_status == "blocked"
            && matches!(provider, "codex" | "claude")
            && c.terminal.kind() != TerminalBackendKind::None
        {
            // Only a fresh screen can provide fallback choices for an approval.
            c.terminal.read_agent(&agent.pane_id).await.ok()
        } else {
            None
        };
        let history = self
            .read_live(key, |live| live.history.clone())
            .flatten()
            .unwrap_or_else(|| Arc::new(history::History::default()));
        if history.available
            && let Some(client) = &client
        {
            client.reconcile_async(&history.async_input);
        }
        let base = pane_key(&c.host.id, selected);
        // Reconciliation must not remove a recovery token during a pause/resume.
        let (pause, observed_token) = if let Ok(_guard) = self.operations.try_lock() {
            let token = lock(&self.paused_processes).get(&base).cloned();
            let pause = if let Some(token) = &token {
                match process::paused(&c.ssh, token).await {
                    Ok(true) => AgentPause::Paused,
                    Ok(false) | Err(process::Error::Identity) => {
                        lock(&self.paused_processes).remove(&base);
                        if let Err(e) = self.persist_pauses() {
                            self.report(&e);
                        }
                        AgentPause::Running
                    }
                    Err(_) => AgentPause::Unknown,
                }
            } else {
                AgentPause::Running
            };
            let current = lock(&self.paused_processes).get(&base).cloned();
            (pause, current)
        } else {
            (
                self.read_live(key, |live| live.agent_pause)
                    .unwrap_or(AgentPause::Unknown),
                lock(&self.paused_processes).get(&base).cloned(),
            )
        };
        // The pane may have moved on during these reads: skip this round, keep the state.
        let source = AgentKey::new(&c.host.id, &agent);
        let current = self.read_live(key, |live| {
            live.active_agent()
                .is_some_and(|a| a.terminal == agent.terminal_id && a.key == source)
        });
        if self.generation.load(Ordering::SeqCst) != generation || current != Some(true) {
            return;
        }
        let runtime = client.as_ref().map(|c| c.runtime());
        let question = runtime.as_ref().and_then(|r| r.question());
        let activity = runtime.as_ref().map(|r| r.phase()).unwrap_or_else(|| {
            if agent.agent_status == "working" {
                ResponseActivity::Thinking
            } else if agent.agent_status == "blocked" {
                ResponseActivity::Waiting
            } else {
                ResponseActivity::Idle
            }
        });
        let mut approval = text.as_deref().and_then(|screen| {
            kite_agent::terminal_choices(agent.agent_status == "blocked", provider, screen)
        });
        if let Some(a) = &mut approval {
            a.id = approval_id(&agent, &a.id);
        }
        if let Some(rpc) = runtime.as_ref().and_then(|r| r.approval()) {
            approval = Some(rpc);
        }
        if question.is_some() {
            approval = None;
        }
        if approval.as_ref().is_some_and(|a| {
            lock(&self.consumed_approvals).contains(&approval_token(&c.host.id, selected, &a.id))
        }) {
            approval = None;
        }
        self.update_state(|state| {
            if let Some(live) = state.live.get_mut(key) {
                if let Some(text) = text {
                    live.agent_output = text;
                }
                live.approval = approval.clone();
                live.question = question.clone();
                if let Some(runtime) = &runtime {
                    live.apply_response(runtime);
                    live.merge_runtime_stream(runtime);
                } else {
                    live.set_response_activity(activity);
                }
                if lock(&self.paused_processes).get(&base) == observed_token.as_ref() {
                    live.agent_pause = pause;
                }
            }
            if question.is_none() && approval.is_none() && agent.agent_status != "blocked" {
                state.pending_details.remove(&key.conversation);
            }
        });
    }

    // Capture the choice at creation, before a slow launch has a provider thread ID.
    // An existing session opened later must never follow another session's changes.
    fn inherit_session_model(
        &self,
        host: &str,
        provider: &str,
        session: &str,
    ) -> Result<(), AppError> {
        let snapshot = self.snapshot();
        let store = lock(&self.store);
        let store = store
            .as_ref()
            .ok_or_else(|| AppError::State("store unavailable".into()))?;
        let mut settings: BTreeMap<AgentKey, Selection> =
            store.read_document("chat-settings")?.unwrap_or_default();
        let previous = settings
            .get(&AgentKey::last_model(host, provider))
            .or_else(|| {
                // Older installs only have per-thread choices.
                let agent = snapshot.agents.iter().find(|agent| {
                    snapshot.selected_host.as_deref() == Some(host)
                        && snapshot.selected_agent.as_ref() == Some(&agent.terminal_id)
                        && agent.agent.as_deref() == Some(provider)
                })?;
                settings.get(&AgentKey::new(host, agent))
            });
        if let Some(previous) = previous {
            let choice = Selection {
                model: previous.model.clone(),
                effort: previous.effort.clone(),
                ..Selection::default()
            };
            settings.insert(AgentKey::draft_model(host, session), choice);
            store.write_document("chat-settings", &settings)?;
        }
        Ok(())
    }

    fn chat_selection(
        &self,
        conversation: &ConversationKey,
        key: &AgentKey,
        client: &ChatClient,
    ) -> Result<Selection, AppError> {
        let guard = lock(&self.store);
        let store = guard
            .as_ref()
            .ok_or_else(|| AppError::State("store unavailable".into()))?;
        let mut settings: BTreeMap<AgentKey, Selection> =
            store.read_document("chat-settings")?.unwrap_or_default();
        let draft = AgentKey::draft_model(&conversation.host, &conversation.conversation);
        if let Some(choice) = settings.remove(&draft) {
            // Resolve with the destination's live catalog. A missing model uses
            // its configured initial choice, and an invalid effort its model default.
            if !settings.contains_key(key) && client.models.iter().any(|m| m.model == choice.model)
            {
                settings.insert(key.clone(), composer::selection(&client.models, &choice)?);
            }
            store.write_document("chat-settings", &settings)?;
        }
        let local = settings.remove(key);
        drop(guard);
        Ok(self.resolve_chat_selection(conversation, client, local))
    }

    fn touch_chat_client(&self, key: &AgentKey) {
        let seq = self.chat_client_clock.fetch_add(1, Ordering::Relaxed) + 1;
        lock(&self.chat_client_used).insert(key.clone(), seq);
    }

    fn selected_chat_client_key(&self) -> Option<AgentKey> {
        let state = lock(&self.state);
        if let Some(selected) = state.selected.as_ref()
            && let Some(agent) = state
                .live
                .get(selected)
                .and_then(|live| live.agent.as_ref())
        {
            return Some(agent.key.clone());
        }
        let host = state.snapshot.selected_host.as_deref()?;
        let selected_agent = state.snapshot.selected_agent.as_deref()?;
        let agent = state
            .snapshot
            .agents
            .iter()
            .find(|agent| agent.terminal_id == selected_agent)?;
        Some(AgentKey::new(host, agent))
    }

    pub(super) fn bump_selection_generation(&self) -> u64 {
        self.selection_generation.fetch_add(1, Ordering::SeqCst) + 1
    }

    pub(super) fn has_active_desktop(&self) -> bool {
        self.desktop_wanted.load(Ordering::SeqCst)
            || lock(&self.pending_pair).is_some()
            || lock(&self.media).is_some()
            || self.snapshot().desktop.phase != DesktopPhase::Idle
            || self
                .desktop_job
                .try_lock()
                .map(|job| job.is_some())
                .unwrap_or(true)
    }

    fn stop_desktop_timeout(&self) -> Duration {
        #[cfg(test)]
        if let Some(custom) = *lock(&self.desktop_stop_timeout) {
            return custom;
        }
        STOP_DESKTOP_TIMEOUT
    }

    async fn await_desktop_stop(&self, job: DesktopJob) {
        let _ = job.cancel.send(true);
        let abort = job.task.abort_handle();
        let timeout = self.stop_desktop_timeout();
        if tokio::time::timeout(timeout, job.task).await.is_err() {
            log::warn!("desktop stop timed out after {timeout:?}; aborting stuck desktop task");
            abort.abort();
        }
    }

    fn chat_client_protected(
        client: &ChatClient,
        key: &AgentKey,
        selected: Option<&AgentKey>,
        extra_protected: Option<&AgentKey>,
        archived_only: bool,
    ) -> bool {
        if archived_only {
            return false;
        }
        selected == Some(key) || extra_protected == Some(key) || client.has_protected_activity()
    }

    fn in_flight_chat_connects(&self, generation: u64) -> usize {
        lock(&self.chat_connecting)
            .values()
            .filter(|slot| slot.generation == generation)
            .count()
    }

    fn chat_invalidation_epoch(&self, key: &AgentKey) -> u64 {
        lock(&self.chat_invalidated_epochs)
            .get(key)
            .copied()
            .unwrap_or(0)
    }

    fn cancel_chat_connect(&self, key: &AgentKey) {
        {
            let mut epochs = lock(&self.chat_invalidated_epochs);
            let entry = epochs.entry(key.clone()).or_insert(0);
            *entry = entry.saturating_add(1);
        }
        let done_tx = {
            let mut slots = lock(&self.chat_connecting);
            if let Some(slot) = slots.get_mut(key) {
                slot.cancelled = true;
                Some(slot.done_tx.clone())
            } else {
                None
            }
        };
        if let Some(done_tx) = done_tx {
            let _ = done_tx.send(ConnectOutcome::Cancelled);
        }
    }

    fn is_chat_target_active(
        &self,
        c: &Connected,
        conversation: &ConversationKey,
        key: &AgentKey,
        agent: &Agent,
    ) -> bool {
        if lock(&self.session_book).is_archived_only(&c.host.id, &conversation.conversation) {
            return false;
        }
        let state = lock(&self.state);
        state.snapshot.agents.iter().any(|a| {
            a.terminal_id == agent.terminal_id
                && a.pane_id == agent.pane_id
                && AgentKey::new(&c.host.id, a) == *key
        })
    }

    fn report_chat_capacity_error(
        &self,
        conversation: &ConversationKey,
        generation: u64,
        bound: &impl Fn(&LiveSession) -> bool,
    ) {
        if self.generation.load(Ordering::SeqCst) != generation {
            return;
        }
        let already_reported = self
            .read_live(conversation, |live| {
                !live.composer.ready
                    && !live.composer.loading
                    && live.composer.details == CHAT_CLIENT_CAPACITY_ERROR
            })
            .unwrap_or(false);
        if !already_reported {
            self.update_live(conversation, |live| {
                if bound(live) {
                    live.composer = Composer {
                        details: CHAT_CLIENT_CAPACITY_ERROR.into(),
                        ..Composer::default()
                    };
                }
            });
        }
    }

    fn prune_closed_chat_clients(
        &self,
        clients: &mut BTreeMap<AgentKey, Arc<ChatClient>>,
    ) -> Vec<Arc<ChatClient>> {
        let closed: Vec<_> = clients
            .iter()
            .filter(|(_, client)| client.is_closed())
            .map(|(key, _)| key.clone())
            .collect();
        let mut retired = Vec::with_capacity(closed.len());
        for key in closed {
            if let Some(client) = clients.remove(&key) {
                retired.push(client);
            }
        }
        lock(&self.chat_client_used).retain(|key, _| clients.contains_key(key));
        retired
    }

    fn prune_archived_chat_clients(
        &self,
        clients: &mut BTreeMap<AgentKey, Arc<ChatClient>>,
    ) -> Vec<Arc<ChatClient>> {
        let archived: Vec<_> = {
            let book = lock(&self.session_book);
            clients
                .keys()
                .filter(|key| book.is_agent_key_archived_only(key))
                .cloned()
                .collect()
        };
        let mut retired = Vec::with_capacity(archived.len());
        for key in archived {
            self.cancel_chat_connect(&key);
            if let Some(client) = clients.remove(&key) {
                retired.push(client);
            }
        }
        lock(&self.chat_client_used).retain(|key, _| clients.contains_key(key));
        retired
    }

    fn evict_idle_chat_clients(
        &self,
        clients: &mut BTreeMap<AgentKey, Arc<ChatClient>>,
        limit: usize,
        in_flight: usize,
        extra_protected: Option<&AgentKey>,
    ) -> Vec<Arc<ChatClient>> {
        let mut retired = Vec::new();
        if clients.len().saturating_add(in_flight) <= limit {
            return retired;
        }
        let selected = self.selected_chat_client_key();
        let archived_keys: BTreeSet<AgentKey> = {
            let book = lock(&self.session_book);
            clients
                .keys()
                .filter(|key| book.is_agent_key_archived_only(key))
                .cloned()
                .collect()
        };
        let mut used = lock(&self.chat_client_used);
        used.retain(|key, _| clients.contains_key(key));
        while clients.len().saturating_add(in_flight) > limit {
            let victim = clients
                .iter()
                .filter(|(key, client)| {
                    !Self::chat_client_protected(
                        client,
                        key,
                        selected.as_ref(),
                        extra_protected,
                        archived_keys.contains(*key),
                    )
                })
                .min_by_key(|(key, _)| (used.get(*key).copied().unwrap_or(0), (*key).clone()))
                .map(|(key, _)| key.clone());
            let Some(victim) = victim else {
                break;
            };
            used.remove(&victim);
            if let Some(client) = clients.remove(&victim) {
                retired.push(client);
            }
        }
        retired
    }

    async fn refresh_composer(
        &self,
        c: &Connected,
        conversation: &ConversationKey,
        agent: &Agent,
        generation: u64,
    ) {
        let Some(reference) = agent
            .agent_session
            .as_ref()
            .filter(|r| providers::managed(&r.agent) && r.kind == "id")
        else {
            return;
        };
        let key = AgentKey::new(&c.host.id, agent);
        let bound = |live: &LiveSession| live.active_agent().is_some_and(|a| a.key == key);
        enum ConnectPlan<'a> {
            Ready(Arc<ChatClient>),
            Wait(watch::Receiver<ConnectOutcome>),
            Connect(ConnectSlotGuard<'a>),
            CapacityExceeded,
            Skip,
        }
        enum ConnectErrorReport {
            Capacity,
            Details(String),
        }
        let started_epoch = self.chat_invalidation_epoch(&key);
        let (client, reused) = loop {
            if self.generation.load(Ordering::SeqCst) != generation
                || c.ssh.is_closed()
                || self.chat_invalidation_epoch(&key) != started_epoch
            {
                return;
            }
            let (plan, retired) = {
                let mut clients = self.chat_clients.lock().await;
                let mut retired = self.prune_closed_chat_clients(&mut clients);
                let in_flight = self.in_flight_chat_connects(generation);
                let plan = if self.generation.load(Ordering::SeqCst) != generation
                    || c.ssh.is_closed()
                    || self.chat_invalidation_epoch(&key) != started_epoch
                    || !self.is_chat_target_active(c, conversation, &key, agent)
                {
                    ConnectPlan::Skip
                } else if let Some(existing) = clients.get(&key).cloned() {
                    self.touch_chat_client(&key);
                    retired.extend(self.evict_idle_chat_clients(
                        &mut clients,
                        MAX_CHAT_CLIENTS,
                        in_flight,
                        Some(&key),
                    ));
                    ConnectPlan::Ready(existing)
                } else if let Some((cancelled, done_rx)) = lock(&self.chat_connecting)
                    .get(&key)
                    .filter(|slot| slot.generation == generation)
                    .map(|slot| {
                        (
                            slot.cancelled || slot.invalidation_epoch != started_epoch,
                            slot.done_rx.clone(),
                        )
                    })
                {
                    if cancelled {
                        ConnectPlan::Skip
                    } else {
                        ConnectPlan::Wait(done_rx)
                    }
                } else if lock(&self.chat_failures)
                    .get(&key)
                    .is_some_and(|retry| Instant::now() < *retry)
                {
                    retired.extend(self.evict_idle_chat_clients(
                        &mut clients,
                        MAX_CHAT_CLIENTS,
                        in_flight,
                        Some(&key),
                    ));
                    ConnectPlan::Skip
                } else {
                    // Evict unselected idle proxies down to leave room for the new stream
                    // before checking the hard ceiling.
                    retired.extend(self.evict_idle_chat_clients(
                        &mut clients,
                        MAX_CHAT_CLIENTS,
                        in_flight.saturating_add(1),
                        Some(&key),
                    ));
                    if clients.len().saturating_add(in_flight) >= MAX_OPEN_CHAT_CLIENTS {
                        ConnectPlan::CapacityExceeded
                    } else {
                        let (done_tx, done_rx) = watch::channel(ConnectOutcome::Pending);
                        let token = self.chat_client_clock.fetch_add(1, Ordering::Relaxed) + 1;
                        lock(&self.chat_connecting).insert(
                            key.clone(),
                            ConnectingSlot {
                                token,
                                generation,
                                invalidation_epoch: started_epoch,
                                done_tx: Arc::new(done_tx),
                                done_rx,
                                cancelled: false,
                            },
                        );
                        ConnectPlan::Connect(ConnectSlotGuard {
                            slots: &self.chat_connecting,
                            key: key.clone(),
                            token,
                            active: true,
                        })
                    }
                };
                (plan, retired)
            };
            drop(retired);
            match plan {
                ConnectPlan::Ready(existing) => break (existing, true),
                ConnectPlan::Skip => return,
                ConnectPlan::Wait(mut done_rx) => {
                    #[cfg(test)]
                    if let Some(hook) = lock(&self.connect_wait_hook).take() {
                        hook.notify_one();
                    }
                    let outcome = done_rx
                        .wait_for(|state| *state != ConnectOutcome::Pending)
                        .await
                        .map(|state| *state)
                        .unwrap_or(ConnectOutcome::Cancelled);
                    if outcome != ConnectOutcome::Installed {
                        return;
                    }
                    continue;
                }
                ConnectPlan::CapacityExceeded => {
                    self.report_chat_capacity_error(conversation, generation, &bound);
                    return;
                }
                ConnectPlan::Connect(guard) => {
                    self.update_live(conversation, |live| {
                        if bound(live) {
                            live.composer.loading = true;
                        }
                    });
                    // Run the SSH channel open and JSON-RPC handshake completely outside
                    // `self.chat_clients` so other healthy sessions never block behind it.
                    let connected_result =
                        ChatClient::connect_verified(&c.ssh, &agent.pane_id, &reference.value)
                            .await;
                    let (installed, stale_client, done_tx, outcome, retired, report_error) = {
                        let mut clients = self.chat_clients.lock().await;
                        let mut retired = self.prune_closed_chat_clients(&mut clients);
                        let (slot_valid, done_tx) = guard.finish();
                        let still_valid = slot_valid
                            && self.generation.load(Ordering::SeqCst) == generation
                            && !c.ssh.is_closed()
                            && self.chat_invalidation_epoch(&key) == started_epoch
                            && self.is_chat_target_active(c, conversation, &key, agent);
                        match connected_result {
                            Ok(connected) => {
                                if still_valid {
                                    lock(&self.chat_failures).remove(&key);
                                    let connected = Arc::new(connected);
                                    if let Some(replaced) =
                                        clients.insert(key.clone(), connected.clone())
                                    {
                                        retired.push(replaced);
                                    }
                                    if let Some(flush) = self
                                        .stage_model_catalog(&reference.agent, &connected.models)
                                    {
                                        tokio::task::spawn_blocking(flush);
                                    }
                                    self.touch_chat_client(&key);
                                    let in_flight = self.in_flight_chat_connects(generation);
                                    retired.extend(self.evict_idle_chat_clients(
                                        &mut clients,
                                        MAX_CHAT_CLIENTS,
                                        in_flight,
                                        Some(&key),
                                    ));
                                    (
                                        Some(connected),
                                        None,
                                        done_tx,
                                        ConnectOutcome::Installed,
                                        retired,
                                        None,
                                    )
                                } else {
                                    (
                                        None,
                                        Some(connected),
                                        done_tx,
                                        ConnectOutcome::Cancelled,
                                        retired,
                                        None,
                                    )
                                }
                            }
                            Err(composer::Error::Ssh(SshError::PersistentStreamLimit)) => (
                                None,
                                None,
                                done_tx,
                                ConnectOutcome::Cancelled,
                                retired,
                                still_valid.then_some(ConnectErrorReport::Capacity),
                            ),
                            Err(error) => {
                                let report_error = if still_valid {
                                    lock(&self.chat_failures).insert(
                                        key.clone(),
                                        Instant::now() + Duration::from_secs(5),
                                    );
                                    Some(ConnectErrorReport::Details(error.to_string()))
                                } else {
                                    None
                                };
                                (
                                    None,
                                    None,
                                    done_tx,
                                    ConnectOutcome::Cancelled,
                                    retired,
                                    report_error,
                                )
                            }
                        }
                    };
                    drop(retired);
                    drop(stale_client);
                    if let Some(tx) = done_tx {
                        let _ = tx.send(outcome);
                    }
                    match report_error {
                        Some(ConnectErrorReport::Capacity) => {
                            self.report_chat_capacity_error(conversation, generation, &bound);
                        }
                        Some(ConnectErrorReport::Details(details))
                            if self.generation.load(Ordering::SeqCst) == generation =>
                        {
                            self.update_live(conversation, |live| {
                                if bound(live) {
                                    live.composer = Composer {
                                        details,
                                        ..Composer::default()
                                    };
                                }
                            });
                        }
                        _ => {}
                    }
                    match installed {
                        Some(connected) => break (connected, false),
                        None => return,
                    }
                }
            }
        };
        if self
            .snapshot()
            .providers
            .iter()
            .any(|p| p.id == reference.agent && p.usage)
        {
            client.refresh_usage(false);
        }
        let _ = client.observe_thread().await;
        if reused {
            self.refresh_standalone_permissions(conversation, &client)
                .await;
        }
        #[cfg(test)]
        {
            let hook = lock(&self.post_observe_hook).take();
            if let Some((entered, proceed)) = hook {
                entered.notify_one();
                proceed.notified().await;
            }
        }
        // Hold `chat_clients` across the entire synchronous post-observe commit
        // boundary (identity + generation + epoch + active re-check, draft
        // consumption via `chat_selection()`, `live` mutation, and watcher
        // spawn) so a superseded client can never consume drafts or clobber a
        // replacement client before it sets `runtime_client_id`.
        let mut observer = client.observer();
        let (retired, pending_snapshot) = {
            let mut clients = self.chat_clients.lock().await;
            let was_current = clients
                .get(&key)
                .is_some_and(|current| Arc::ptr_eq(current, &client));
            let mut retired = self.prune_closed_chat_clients(&mut clients);
            let _ = observer.borrow_and_update();
            let (runtime, closed) = observer.snapshot();
            let valid_target = self.generation.load(Ordering::SeqCst) == generation
                && !c.ssh.is_closed()
                && self.chat_invalidation_epoch(&key) == started_epoch
                && self.is_chat_target_active(c, conversation, &key, agent);
            if closed && was_current {
                if let Some(dead) = clients.remove(&key) {
                    retired.push(dead);
                }
                lock(&self.chat_client_used).remove(&key);
            }
            let pending_snapshot = if !valid_target || !was_current {
                None
            } else if closed {
                // Never mark `Composer.ready = true` on a dead client; route its
                // final closed state cleanly while still under `chat_clients`.
                self.update_live_deferred(conversation, |live| {
                    if bound(live) && live.runtime_client_id.is_none_or(|id| id == client.id()) {
                        live.composer.ready = false;
                        live.composer.loading = false;
                        live.route(&runtime);
                        if let Some(error) = &runtime.error {
                            live.composer.details.clone_from(error);
                        }
                    }
                })
                .1
            } else {
                #[cfg(test)]
                {
                    let hook = lock(&self.post_snapshot_hook).take();
                    if let Some((entered, proceed)) = hook {
                        entered.notify_one();
                        proceed.notified().await;
                    }
                }
                let stored = self
                    .chat_selection(conversation, &key, &client)
                    .unwrap_or_else(|_| client.initial.clone());
                let mut selected = composer::selection(&client.models, &stored)
                    .unwrap_or_else(|_| client.initial.clone());
                let owner_settings = client.session_settings();
                selected.settings.retain(|id, value| {
                    owner_settings.iter().any(|setting| {
                        setting.id == *id
                            && setting.options.iter().any(|option| option.value == *value)
                    })
                });
                let settings = client.displayed_settings(&selected);
                let uploads = lock(&self.uploads).get(&key).cloned().unwrap_or_default();
                let skills = lock(&self.skill_drafts)
                    .get(&key)
                    .cloned()
                    .unwrap_or_default();
                let usage = client.usage();
                let mut closed_during_commit = false;
                let snapshot = self
                    .update_live_deferred(conversation, |live| {
                        // Re-check `observer.snapshot()` WHILE holding `self.state` — the exact
                        // synchronization point shared with `watch_client_runtime` — so a
                        // pre-EOF `closed = false` snapshot can never overwrite a concurrent
                        // watcher's `ready = false` clear with `ready = true` while that
                        // watcher is still unwinding (`!job.is_finished()`).
                        let _ = observer.borrow_and_update();
                        let (fresh_runtime, fresh_closed) = observer.snapshot();
                        #[cfg(test)]
                        if !fresh_closed
                            && let Some(hook) = lock(&self.pre_spawn_watcher_hook).take()
                        {
                            hook();
                        }
                        if fresh_closed {
                            closed_during_commit = true;
                            if bound(live)
                                && live.runtime_client_id.is_none_or(|id| id == client.id())
                            {
                                live.composer.ready = false;
                                live.composer.loading = false;
                                live.route(&fresh_runtime);
                                if let Some(error) = &fresh_runtime.error {
                                    live.composer.details.clone_from(error);
                                }
                            }
                            return;
                        }
                        if bound(live) && live.runtime_client_id.is_none_or(|id| id <= client.id())
                        {
                            let last_history = fresh_runtime.history_revision();
                            let failure_item_id =
                                fresh_runtime.failure_item_id().map(str::to_owned);
                            let error_details = fresh_runtime.error.clone().unwrap_or_default();
                            live.composer = Composer {
                                ready: true,
                                details: error_details,
                                failure_item_id,
                                models: client.models.clone(),
                                selection: selected,
                                settings,
                                uploads,
                                skills,
                                usage,
                                ..Composer::default()
                            };
                            let same_watcher = live.runtime_client_id == Some(client.id())
                                && live
                                    .runtime_job
                                    .as_ref()
                                    .is_some_and(|job| !job.is_finished());
                            if !same_watcher {
                                if let Some(old) = live.runtime_job.take() {
                                    old.abort();
                                }
                                live.runtime_client_id = Some(client.id());
                                live.merge_runtime_stream(&fresh_runtime);
                                live.runtime_job = Some(tokio::spawn(watch_client_runtime(
                                    self.self_weak.clone(),
                                    conversation.clone(),
                                    key.clone(),
                                    observer,
                                    last_history,
                                    generation,
                                )));
                            }
                        }
                    })
                    .1;
                if closed_during_commit {
                    if let Some(dead) = clients.remove(&key) {
                        retired.push(dead);
                    }
                    lock(&self.chat_client_used).remove(&key);
                }
                snapshot
            };
            (retired, pending_snapshot)
        };
        drop(retired);
        if let Some(snapshot) = pending_snapshot {
            self.observer.changed(snapshot);
        }
    }

    pub async fn reload_composer(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            lock(&core.chat_failures).clear();
            if let Some(key) = core.selected()
                && let Some(agent) = core.snapshot().selected_agent
            {
                core.refresh_agent(&c, &key, &agent, core.generation.load(Ordering::SeqCst))
                    .await;
            }
            Ok(())
        })
        .await
    }

    pub async fn refresh_account_usage(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            let generation = core.generation.load(Ordering::SeqCst);
            let snapshot = core.snapshot();
            let agent = snapshot
                .agents
                .iter()
                .find(|a| Some(&a.terminal_id) == snapshot.selected_agent.as_ref())
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            let key = AgentKey::new(&c.host.id, agent);
            let client = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .cloned()
                .ok_or_else(|| AppError::State("chat backend unavailable".into()))?;
            client.refresh_usage(true);
            if core.generation.load(Ordering::SeqCst) == generation {
                let conversation = core.agent_conversation(&c.host.id, agent);
                core.update_live(&conversation, |live| {
                    if live.agent.as_ref().is_some_and(|a| a.key == key) {
                        live.composer.usage = client.usage();
                    }
                });
            }
            Ok(())
        })
        .await
    }

    pub async fn set_chat_model(
        self: &Arc<Self>,
        id: String,
        model: String,
        effort: String,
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
            let client = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .cloned()
                .ok_or_else(|| AppError::State("chat backend unavailable".into()))?;
            let candidate = client
                .models
                .iter()
                .find(|m| m.model == model)
                .ok_or_else(|| AppError::State("model unavailable".into()))?;
            if !(candidate
                .supported_reasoning_efforts
                .iter()
                .any(|e| e.reasoning_effort == effort)
                || candidate.supported_reasoning_efforts.is_empty() && effort.is_empty())
            {
                return Err(AppError::State("reasoning effort unavailable".into()));
            }
            let mut selected = Selection {
                model,
                effort,
                ..Selection::default()
            };
            {
                let store = lock(&core.store);
                let store = store
                    .as_ref()
                    .ok_or_else(|| AppError::State("store unavailable".into()))?;
                let mut settings: BTreeMap<AgentKey, Selection> =
                    store.read_document("chat-settings")?.unwrap_or_default();
                // Only the model and effort are defaults for future sessions.
                if let Some(reference) = &agent.agent_session {
                    settings.insert(
                        AgentKey::last_model(&c.host.id, &reference.agent),
                        selected.clone(),
                    );
                }
                if let Some(previous) = settings.get(&key) {
                    selected.settings = previous.settings.clone();
                    selected.service_tier = previous.service_tier.clone();
                }
                selected = composer::selection(&client.models, &selected)?;
                settings.insert(key, selected.clone());
                store.write_document("chat-settings", &settings)?;
            }
            let conversation = core.agent_conversation(&c.host.id, &agent);
            let selected = core.resolve_chat_selection(&conversation, &client, Some(selected));
            core.update_live(&conversation, |live| {
                live.composer.settings = client.displayed_settings(&selected);
                live.composer.selection = selected;
            });
            Ok(())
        })
        .await
    }

    pub async fn upload_attachment(
        self: &Arc<Self>,
        id: String,
        local_path: String,
        name: String,
        mime: String,
        retry_id: Option<String>,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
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
            if !core.chat_clients.lock().await.contains_key(&key) {
                return Err(AppError::State("chat backend unavailable".into()));
            }
            if !core
                .snapshot()
                .providers
                .iter()
                .any(|p| Some(p.id.as_str()) == agent.agent.as_deref() && p.attachments)
            {
                return Err(AppError::State(
                    "attachments are unavailable for this harness".into(),
                ));
            }
            let upload_id = format!("{}{}", new_device_id()?, new_device_id()?);
            let size = tokio::fs::metadata(&local_path)
                .await
                .map_err(|e| AppError::State(e.to_string()))?
                .len();
            if size == 0 || size > composer::MAX_FILE {
                return Err(AppError::State(
                    "attachment must be 1 byte to 25 MiB".into(),
                ));
            }
            {
                let mut all = lock(&core.uploads);
                let files = all.entry(key.clone()).or_default();
                if let Some(retry) = retry_id {
                    let position = files
                        .iter()
                        .position(|u| u.attachment.id == retry && u.failed)
                        .ok_or_else(|| AppError::State("upload retry expired".into()))?;
                    files.remove(position);
                }
                if files.len() >= 5 {
                    return Err(AppError::State(
                        "maximum five attachments per message".into(),
                    ));
                }
                files.push(Upload {
                    attachment: composer::Attachment {
                        id: upload_id.clone(),
                        name: name.clone(),
                        mime: mime.clone(),
                        size,
                        path: String::new(),
                    },
                    sent: 0,
                    failed: false,
                    local_path: local_path.clone(),
                });
            }
            core.publish_uploads(&conversation, &key);
            let last = std::sync::Mutex::new(Instant::now());
            let result = composer::upload(&c.ssh, &local_path, &upload_id, &name, &mime, |sent| {
                if sent != size && lock(&last).elapsed() < Duration::from_millis(200) {
                    return;
                }
                *lock(&last) = Instant::now();
                if let Some(upload) = lock(&core.uploads)
                    .get_mut(&key)
                    .and_then(|u| u.iter_mut().find(|u| u.attachment.id == upload_id))
                {
                    upload.sent = sent;
                }
                core.publish_uploads(&conversation, &key);
            })
            .await;
            if core.generation.load(Ordering::SeqCst) != generation {
                if let Some(upload) = lock(&core.uploads)
                    .get_mut(&key)
                    .and_then(|u| u.iter_mut().find(|u| u.attachment.id == upload_id))
                {
                    upload.failed = true;
                }
                return Err(AppError::State("host changed during upload".into()));
            }
            if let Some(upload) = lock(&core.uploads)
                .get_mut(&key)
                .and_then(|u| u.iter_mut().find(|u| u.attachment.id == upload_id))
            {
                match &result {
                    Ok(file) => {
                        upload.attachment = file.clone();
                        upload.sent = file.size;
                    }
                    Err(_) => {
                        upload.failed = true;
                    }
                }
            }
            core.publish_uploads(&conversation, &key);
            result.map(|_| ()).map_err(Into::into)
        })
        .await
    }
    fn publish_uploads(&self, conversation: &ConversationKey, key: &AgentKey) {
        let uploads = lock(&self.uploads).get(key).cloned().unwrap_or_default();
        self.update_live(conversation, |live| {
            if live.agent.as_ref().is_some_and(|a| a.key == *key) {
                live.composer.uploads = uploads;
            }
        });
    }
    pub async fn remove_attachment(
        self: &Arc<Self>,
        id: String,
        upload_id: String,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            let agent = core
                .snapshot()
                .agents
                .into_iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            let key = AgentKey::new(&c.host.id, &agent);
            if let Some(files) = lock(&core.uploads).get_mut(&key) {
                files.retain(|u| u.attachment.id != upload_id);
            }
            core.publish_uploads(&core.agent_conversation(&c.host.id, &agent), &key);
            Ok(())
        })
        .await
    }

    pub async fn trust_host(
        self: &Arc<Self>,
        host_id: String,
        fingerprint: String,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let pending = core
                .snapshot()
                .pending_key
                .ok_or_else(|| AppError::State("host confirmation expired".into()))?;
            if pending.host_id != host_id || pending.fingerprint != fingerprint {
                return Err(AppError::State("host confirmation changed".into()));
            }
            core.persister.mutate_hosts_sync(&core.store, |store| {
                store.trust_host(&pending.address, pending.public_key)?;
                Ok(())
            })?;
            core.connect(host_id).await
        })
        .await
    }
    pub async fn forget_host(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let host = core.host(&id)?;
            core.set_connection_intent(None)?;
            core.disconnect_inner(true).await?;
            core.persister.mutate_hosts_sync(&core.store, |store| {
                store.forget_host(&host.address(), &id)?;
                Ok(())
            })?;
            core.update(|s| {
                if s.failure
                    .as_ref()
                    .is_some_and(|f| f.code == FailureCode::HostKeyChanged)
                {
                    s.failure = None;
                }
            });
            Ok(())
        })
        .await
    }
    pub async fn disconnect(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            core.set_connection_intent(None)?;
            core.disconnect_inner(true).await
        })
        .await
    }
    /// Flush caches and close live transports for app exit while keeping
    /// persisted connection intents so relaunch reconnects saved hosts.
    pub async fn shutdown(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            core.disconnect_inner(false).await
        })
        .await
    }
    async fn disconnect_inner(&self, notify: bool) -> Result<(), AppError> {
        self.disconnect_inner_mode(notify, false).await
    }
    async fn disconnect_inner_mode(
        &self,
        notify: bool,
        preserve_desktop_intent: bool,
    ) -> Result<(), AppError> {
        if let Some(job) = lock(&self.recovery_job).take() {
            job.abort();
        }
        if let Some(job) = lock(&self.notification_job).take() {
            job.abort();
        }
        self.flush_history_caches(true)?;
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.stop_desktop_inner(preserve_desktop_intent).await;
        let connect = lock(&self.connect_job).take();
        if let Some(task) = connect {
            task.abort();
            let _ = task.await;
        }
        let poll = lock(&self.poll_job).take();
        if let Some(task) = poll {
            task.abort();
            let _ = task.await;
        }
        let old = lock(&self.connected).take();
        if let Some(old) = old {
            let _ = old.ssh.close().await;
        }
        let retired = self.update_state(|state| {
            let s = &mut state.snapshot;
            if notify {
                s.connection = ConnectionPhase::Disconnected;
            }
            s.pending_key = None;
            s.connection_step = ConnectionStep::Idle;
            s.terminal_backend = TerminalBackendKind::None;
            s.terminal_version = None;
            s.terminal_path = None;
            s.capability = None;
            s.host_key_fingerprint = None;
            s.host_resources = None;
            s.resources_observed_at = None;
            s.agents.clear();
            s.providers.clear();
            state.pending_details.clear();
            // Only a saved conversation outlives the panes of this connection.
            if s.selected_session.is_none() {
                state.selected = None;
                state.selection_commit_seq = state.selection_commit_seq.wrapping_add(1);
            }
            state.live.detach(&lock(&self.session_book))
        });
        self.retire(retired);
        if let Err(error) = self.persist_live_histories() {
            self.report(&error);
        }
        lock(&self.consumed_approvals).clear();
        lock(&self.agent_starts).clear();
        let (retired_clients, cancelled_connects) = {
            let mut clients = self.chat_clients.lock().await;
            let retired = std::mem::take(&mut *clients);
            let cancelled = std::mem::take(&mut *lock(&self.chat_connecting));
            lock(&self.chat_invalidated_epochs).clear();
            lock(&self.chat_client_used).clear();
            (retired, cancelled)
        };
        drop(retired_clients);
        for slot in cancelled_connects.into_values() {
            let _ = slot.done_tx.send(ConnectOutcome::Cancelled);
        }
        lock(&self.chat_failures).clear();
        for files in lock(&self.uploads).values_mut() {
            for file in files {
                if file.attachment.path.is_empty() {
                    file.failed = true;
                }
            }
        }
        self.restore_session_cache();
        Ok(())
    }

    pub async fn select_agent(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let snapshot = core.snapshot();
            let agent = snapshot.agents.iter().find(|a| a.terminal_id == id);
            let (Some(host), Some(agent)) = (&snapshot.selected_host, agent) else {
                return Err(AppError::State("agent unavailable".into()));
            };
            let target_gen = core.bump_selection_generation();
            core.commit_selection_if_generation(
                target_gen,
                Some(core.agent_conversation(host, agent)),
                None,
                |_, _| {},
            );
            if let Ok(c) = core.connection() {
                core.refresh_selected(&c, core.generation.load(Ordering::SeqCst), false)
                    .await?;
            }
            Ok(())
        })
        .await
    }
    pub async fn prompt_agent(self: &Arc<Self>, id: String, text: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let generation = core.generation.load(Ordering::SeqCst);
            if lock(&core.paused_processes).contains_key(&pane_key(&c.host.id, &id)) {
                return Err(AppError::State(
                    "resume the tracked agent process before submitting input".into(),
                ));
            }
            if text.len() > 65536 {
                return Err(AppError::State("invalid prompt length".into()));
            }
            let agent = core
                .snapshot()
                .agents
                .into_iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            require_prompt_ready(&core.snapshot(), &agent)?;
            core.require_confirmed_agent(&c.host.id, &agent)?;
            if core.snapshot().selected_agent.as_deref() == Some(&id)
                && core.snapshot().agent_pause != AgentPause::Running
            {
                return Err(AppError::State(
                    "resume the agent before submitting a prompt".into(),
                ));
            }
            let conversation = core.agent_conversation(&c.host.id, &agent);
            let previous: BTreeSet<String> = core
                .read_live(&conversation, |live| {
                    live.conversation.iter().map(|m| m.id.clone()).collect()
                })
                .unwrap_or_default();
            let key = AgentKey::new(&c.host.id, &agent);
            let files = lock(&core.uploads).get(&key).cloned().unwrap_or_default();
            let skills = lock(&core.skill_drafts)
                .get(&key)
                .map(|d| d.selected.clone())
                .unwrap_or_default();
            if text.trim().is_empty() && files.is_empty() && skills.is_empty() {
                return Err(AppError::State("invalid prompt length".into()));
            }
            if files
                .iter()
                .any(|u| u.failed || u.attachment.path.is_empty())
            {
                return Err(AppError::State(
                    "wait for all attachments to upload or remove failed files".into(),
                ));
            }
            let attachments: Vec<_> = files.iter().map(|u| u.attachment.clone()).collect();
            let managed = agent.agent.as_deref().is_some_and(providers::managed);
            let standalone = if managed {
                core.standalone_params()?
            } else {
                None
            };
            let blocks = composer::prompt_blocks(&text, &attachments, &skills);
            core.update_live(&conversation, |live| {
                live.set_response_activity(ResponseActivity::Sending);
                live.composer.failure_item_id = None;
            });
            if !core
                .snapshot()
                .providers
                .iter()
                .any(|p| Some(p.id.as_str()) == agent.agent.as_deref())
            {
                return Err(AppError::State("selected harness is unavailable".into()));
            }
            let result = if managed {
                core.touch_chat_client(&key);
                let client = core
                    .chat_clients
                    .lock()
                    .await
                    .get(&key)
                    .cloned()
                    .ok_or_else(|| AppError::State("Codex chat backend requires setup".into()))?;
                let selected = core
                    .chat_selection(&conversation, &key, &client)
                    .unwrap_or_else(|_| client.initial.clone());
                client
                    .send_with_params(&blocks, &selected, &skills, standalone)
                    .await
                    .map_err(AppError::from)
            } else {
                if !files.is_empty() || !skills.is_empty() {
                    return Err(AppError::State(
                        "attachments and skills require the Codex backend".into(),
                    ));
                }
                c.terminal
                    .prompt_agent(&agent.pane_id, &text)
                    .await
                    .map_err(AppError::from)
            };
            let runtime = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .map(|c| c.runtime());
            let conversation = core.agent_conversation(&c.host.id, &agent);
            core.update_live(&conversation, |live| {
                if let Some(runtime) = &runtime {
                    live.apply_response(runtime);
                } else {
                    live.set_response_activity(if result.is_ok() {
                        ResponseActivity::Thinking
                    } else {
                        ResponseActivity::Failed
                    });
                }
            });
            if core.generation.load(Ordering::SeqCst) != generation {
                return Err(AppError::State(
                    "host changed during prompt submission".into(),
                ));
            }
            if let Err(e) = &result {
                core.report(e);
            }
            if result.is_ok() {
                let item = Item::new(format!("local-{}", new_device_id()?), Role::User, blocks)
                    .with_selected_skills(&skills);
                if let Some(staged) = lock(&core.uploads).get_mut(&key) {
                    staged.retain(|u| {
                        !files
                            .iter()
                            .any(|sent| sent.attachment.id == u.attachment.id)
                    });
                }
                core.publish_uploads(&conversation, &key);
                if let Some(draft) = lock(&core.skill_drafts).get_mut(&key) {
                    draft.sent(&skills);
                }
                core.publish_skills(&conversation, &key);
                // Stage the optimistic row immediately after send succeeds (before note_sent_prompt
                // SSH round trip) so fast live deltas on a brand-new session appear right away (B-C13).
                core.update_live(&core.agent_conversation(&c.host.id, &agent), |live| {
                    if core.generation.load(Ordering::SeqCst) == generation {
                        live.stage_pending(PendingItem::new(item.clone(), previous));
                    }
                });
                if let Err(error) = core.note_sent_prompt(&c, &agent, &item).await {
                    core.report(&error);
                }
            }
            result
        })
        .await
    }

    pub async fn interrupt_agent(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let generation = core.generation.load(Ordering::SeqCst);
            let snapshot = core.snapshot();
            if snapshot.selected_agent.as_deref() != Some(&id) {
                return Err(AppError::State("selected agent changed".into()));
            }
            if snapshot.agent_pause != AgentPause::Running
                || lock(&core.paused_processes).contains_key(&pane_key(&c.host.id, &id))
            {
                return Err(AppError::State(
                    "resume the agent before interrupting".into(),
                ));
            }
            let agent = snapshot
                .agents
                .iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            require_prompt_ready(&snapshot, agent)?;
            let provider = snapshot
                .providers
                .iter()
                .find(|p| Some(p.id.as_str()) == agent.agent.as_deref())
                .ok_or_else(|| AppError::State("selected harness is unavailable".into()))?;
            if provider.managed_chat {
                let client = core
                    .chat_clients
                    .lock()
                    .await
                    .get(&AgentKey::new(&c.host.id, agent))
                    .cloned()
                    .ok_or_else(|| AppError::State("chat connection unavailable".into()))?;
                client.interrupt().await?;
                let runtime = client.runtime();
                let conversation = core.agent_conversation(&c.host.id, agent);
                core.update_state(|state| {
                    if core.generation.load(Ordering::SeqCst) != generation {
                        return;
                    }
                    let next_question = runtime.question();
                    let next_approval = runtime.approval();
                    if let Some(live) = state.live.get_mut(&conversation)
                        && live.agent.as_ref().is_some_and(|a| a.terminal == id)
                    {
                        live.apply_response(&runtime);
                        live.question = next_question.clone();
                        live.approval = next_approval.clone();
                        live.merge_runtime_stream(&runtime);
                    }
                    if next_question.is_none() && next_approval.is_none() {
                        state.pending_details.remove(&conversation.conversation);
                        if let Some(session) = state
                            .snapshot
                            .sessions
                            .iter_mut()
                            .find(|s| s.id == conversation.conversation)
                            && matches!(session.status.as_str(), "blocked" | "question")
                        {
                            session.status = "idle".into();
                        }
                    }
                });
            } else if provider.terminal {
                let live = core
                    .fetch_agents(&c)
                    .await?
                    .into_iter()
                    .find(|a| {
                        a.terminal_id == id
                            && a.pane_id == agent.pane_id
                            && a.agent_session == agent.agent_session
                    })
                    .ok_or_else(|| AppError::State("agent session changed".into()))?;
                if live.agent_status == "working" || live.agent_status == "blocked" {
                    c.terminal
                        .send_keys(&live.pane_id, &["Escape".into()])
                        .await?;
                }
            } else {
                return Err(AppError::State("harness interruption unavailable".into()));
            }
            Ok(())
        })
        .await
    }

    pub async fn refresh_terminal_output(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            let key = core
                .selected()
                .ok_or_else(|| AppError::State("no selected conversation".into()))?;
            let binding = core
                .read_live(&key, |live| live.active_agent().cloned())
                .flatten()
                .filter(|binding| binding.terminal == id)
                .ok_or_else(|| AppError::State("selected agent changed".into()))?;
            let agent = c
                .terminal
                .agents()
                .await?
                .into_iter()
                .find(|agent| {
                    agent.terminal_id == id && AgentKey::new(&c.host.id, agent) == binding.key
                })
                .ok_or_else(|| AppError::State("agent session changed".into()))?;
            let text = c.terminal.read_agent(&agent.pane_id).await?;
            if core.generation.load(Ordering::SeqCst) == c.generation
                && core.observer.history_visible()
                && core.selected().as_ref() == Some(&key)
            {
                core.update_live(&key, |live| {
                    if live
                        .active_agent()
                        .is_some_and(|active| active.key == binding.key)
                    {
                        live.agent_output = text;
                    }
                });
            }
            Ok(())
        })
        .await
    }

    pub async fn send_agent_key(self: &Arc<Self>, id: String, key: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            if !matches!(
                key.as_str(),
                "Up" | "Down" | "Left" | "Right" | "Enter" | "Escape" | "Tab"
            ) {
                return Err(AppError::State("unsupported terminal key".into()));
            }
            let c = core.connection()?;
            if lock(&core.paused_processes).contains_key(&pane_key(&c.host.id, &id)) {
                return Err(AppError::State(
                    "resume the tracked agent process before submitting input".into(),
                ));
            }
            if core.snapshot().selected_agent.as_deref() != Some(&id) {
                return Err(AppError::State("selected agent changed".into()));
            }
            let agent = c
                .terminal
                .agents()
                .await?
                .into_iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            core.require_confirmed_agent(&c.host.id, &agent)?;
            c.terminal.send_keys(&agent.pane_id, &[key]).await?;
            Ok(())
        })
        .await
    }

    pub async fn respond_approval(
        self: &Arc<Self>,
        id: String,
        request: String,
        choice: u32,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            if lock(&core.paused_processes).contains_key(&pane_key(&c.host.id, &id)) {
                return Err(AppError::State(
                    "resume the tracked agent process before submitting input".into(),
                ));
            }
            let agent = core
                .fetch_agents(&c)
                .await?
                .into_iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            core.require_confirmed_agent(&c.host.id, &agent)?;
            if sessions::record_for_agent(&c.host.id, &lock(&core.session_book), &agent)
                .is_some_and(|r| r.is_delegated_child())
            {
                return Err(AppError::State(
                    "child approval belongs to its parent".into(),
                ));
            }
            if request.starts_with("rpc-") {
                let key = AgentKey::new(&c.host.id, &agent);
                core.touch_chat_client(&key);
                let client = core
                    .chat_clients
                    .lock()
                    .await
                    .get(&key)
                    .cloned()
                    .ok_or_else(|| AppError::State("approval connection expired".into()))?;
                client.approve(&request, choice).await?;
                let conversation = core.agent_conversation(&c.host.id, &agent);
                let runtime = client.runtime();
                let next_phase = runtime.phase();
                core.update_state(|state| {
                    if let Some(live) = state.live.get_mut(&conversation) {
                        live.approval = None;
                        live.apply_response(&runtime);
                    }
                    if state
                        .pending_details
                        .get(&conversation.conversation)
                        .is_some_and(|d| d.kind == InboxPendingActionKind::Approval)
                    {
                        state.pending_details.remove(&conversation.conversation);
                    }
                    if let Some(session) = state
                        .snapshot
                        .sessions
                        .iter_mut()
                        .find(|s| s.id == conversation.conversation)
                        && session.status == "blocked"
                    {
                        session.status = if next_phase == ResponseActivity::Idle {
                            "idle".into()
                        } else {
                            "working".into()
                        };
                    }
                });
                return Ok(());
            }
            let text = c.terminal.read_agent(&agent.pane_id).await?;
            let provider = agent
                .agent_session
                .as_ref()
                .map(|s| s.agent.as_str())
                .or(agent.agent.as_deref())
                .unwrap_or_default();
            let approval =
                kite_agent::terminal_choices(agent.agent_status == "blocked", provider, &text)
                    .ok_or_else(|| AppError::State("approval is no longer available".into()))?;
            let keys = approval_action(&agent, &approval, &request, choice)?;
            let token = approval_token(&c.host.id, &id, &request);
            if !lock(&core.consumed_approvals).insert(token) {
                return Err(AppError::State("approval was already submitted".into()));
            }
            let conversation = core.agent_conversation(&c.host.id, &agent);
            core.update_state(|state| {
                if let Some(live) = state.live.get_mut(&conversation) {
                    live.approval = None;
                }
                if state
                    .pending_details
                    .get(&conversation.conversation)
                    .is_some_and(|d| d.kind == InboxPendingActionKind::Approval)
                {
                    state.pending_details.remove(&conversation.conversation);
                }
                if let Some(session) = state
                    .snapshot
                    .sessions
                    .iter_mut()
                    .find(|s| s.id == conversation.conversation)
                    && session.status == "blocked"
                {
                    session.status = "working".into();
                }
            });
            let result = c
                .terminal
                .send_keys(&agent.pane_id, &keys)
                .await
                .map_err(AppError::from);
            if let Err(e) = &result {
                core.report(e);
            }
            result
        })
        .await
    }

    pub async fn answer_question(
        self: &Arc<Self>,
        id: String,
        request: String,
        answers: Vec<QuestionAnswer>,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let snapshot = core.snapshot();
            if snapshot.selected_agent.as_ref() != Some(&id)
                || snapshot.question.as_ref().is_none_or(|q| q.id != request)
            {
                return Err(AppError::State("question selection changed".into()));
            }
            if lock(&core.paused_processes).contains_key(&pane_key(&c.host.id, &id)) {
                return Err(AppError::State("resume the agent before answering".into()));
            }
            let agent = snapshot
                .agents
                .iter()
                .find(|a| a.terminal_id == id)
                .ok_or_else(|| AppError::State("agent unavailable".into()))?;
            core.require_confirmed_agent(&c.host.id, agent)?;
            let key = AgentKey::new(&c.host.id, agent);
            core.touch_chat_client(&key);
            let client = core
                .chat_clients
                .lock()
                .await
                .get(&key)
                .cloned()
                .ok_or_else(|| AppError::State("question connection unavailable".into()))?;
            let generation = core.generation.load(Ordering::SeqCst);
            let replies = snapshot.question.as_ref().unwrap().reply_records(&answers);
            client
                .answer_with_params(&request, &answers, core.standalone_params()?)
                .await?;
            if core.generation.load(Ordering::SeqCst) != generation {
                return Ok(());
            }
            let item = Item::new(
                format!("local-question-{}", fingerprint(&request)),
                Role::User,
                replies.into_iter().map(Block::QuestionReply).collect(),
            );
            let previous = snapshot
                .conversation
                .iter()
                .map(|m| m.id.clone())
                .collect::<BTreeSet<_>>();
            let runtime = client.runtime();
            let conversation = core.agent_conversation(&c.host.id, agent);
            core.update_state(|state| {
                if core.generation.load(Ordering::SeqCst) != generation {
                    return;
                }
                let next_question = runtime.question();
                let next_phase = runtime.phase();
                if let Some(live) = state.live.get_mut(&conversation) {
                    live.question = next_question.clone();
                    live.apply_response(&runtime);
                    live.stage_pending(PendingItem::new(item, previous));
                }
                if next_question.is_none() {
                    if state
                        .pending_details
                        .get(&conversation.conversation)
                        .is_some_and(|d| d.kind == InboxPendingActionKind::Question)
                    {
                        state.pending_details.remove(&conversation.conversation);
                    }
                    if let Some(session) = state
                        .snapshot
                        .sessions
                        .iter_mut()
                        .find(|s| s.id == conversation.conversation)
                        && session.status == "question"
                    {
                        session.status = if next_phase == ResponseActivity::Idle {
                            "idle".into()
                        } else {
                            "working".into()
                        };
                    }
                }
            });
            Ok(())
        })
        .await
    }

    pub async fn set_agent_paused(
        self: &Arc<Self>,
        id: String,
        paused: bool,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let key = pane_key(&c.host.id, &id);
            let conversation = core
                .snapshot()
                .agents
                .iter()
                .find(|a| a.terminal_id == id)
                .map(|agent| core.agent_conversation(&c.host.id, agent));
            let set_pause = |pause| {
                if let Some(conversation) = &conversation {
                    core.update_live(conversation, |live| live.agent_pause = pause);
                }
            };
            let result = async {
                if paused {
                    let api = c.terminal.api().ok_or_else(|| {
                        AppError::State(
                            "process pause is not supported by this terminal backend".into(),
                        )
                    })?;
                    let agent = api
                        .agents()
                        .await?
                        .into_iter()
                        .find(|a| a.terminal_id == id)
                        .ok_or_else(|| AppError::State("agent unavailable".into()))?;
                    if !core
                        .snapshot()
                        .providers
                        .iter()
                        .any(|p| p.pause && Some(p.id.as_str()) == agent.agent.as_deref())
                    {
                        return Err(AppError::State(
                            "process pause is not supported by this host/provider".into(),
                        ));
                    }
                    let token = process::prepare(api, &c.ssh, &agent).await?;
                    lock(&core.paused_processes).insert(key.clone(), token.clone());
                    core.persist_pauses()?;
                    set_pause(AgentPause::Unknown);
                    process::signal(&c.ssh, &token, true).await?;
                } else {
                    let token = lock(&core.paused_processes)
                        .get(&key)
                        .cloned()
                        .ok_or_else(|| AppError::State("no tracked paused process".into()))?;
                    process::signal(&c.ssh, &token, false).await?;
                    lock(&core.paused_processes).remove(&key);
                    core.persist_pauses()?;
                }
                set_pause(if paused {
                    AgentPause::Paused
                } else {
                    AgentPause::Running
                });
                Ok::<_, AppError>(())
            }
            .await;
            if let Err(e) = &result {
                core.report(e);
            }
            result
        })
        .await
    }

    fn persist_pauses(&self) -> Result<(), AppError> {
        let records = lock(&self.paused_processes).clone();
        lock(&self.store)
            .as_ref()
            .ok_or_else(|| AppError::State("not initialized".into()))?
            .write_document("paused-processes", &records)?;
        Ok(())
    }
    pub async fn clear_failure(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            core.update(|s| s.failure = None);
            Ok(())
        })
        .await
    }

    fn identity(&self) -> Result<Arc<Identity>, AppError> {
        match self
            .secrets
            .read("sunshine-identity")
            .map_err(AppError::State)?
        {
            Some(bytes) => Ok(Arc::new(Identity::from_secret(&bytes)?)),
            None => {
                let id = Identity::generate()?;
                self.secrets
                    .write("sunshine-identity", &id.to_secret()?)
                    .map_err(AppError::State)?;
                Ok(Arc::new(id))
            }
        }
    }
    async fn client(&self, c: &Connected) -> Result<Client, AppError> {
        let node = composer::require_node(&c.ssh).await?;
        let host = configured_host(&c.host, &node)?;
        let data = lock(&self.store)
            .as_ref()
            .ok_or_else(|| AppError::State("not initialized".into()))?
            .data()
            .clone();
        Ok(Client::new(
            c.ssh.clone(),
            stream_endpoint(&host),
            data.device_id,
            self.identity()?,
            data.paired_servers
                .get(&c.host.id)
                .map(|p| p.certificate_pem.as_str()),
        )?)
    }

    pub async fn start_desktop(self: &Arc<Self>, sink: Arc<dyn MediaSink>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.desktop_operations.lock().await;
            core.stop_desktop_inner(false).await;
            let c = core.connection()?;
            let generation = core.desktop_generation.fetch_add(1, Ordering::SeqCst) + 1;
            let (tx, rx) = watch::channel(false);
            sink.set_takeover(false);
            core.desktop_wanted.store(true, Ordering::SeqCst);
            *lock(&core.media) = Some(sink.clone());
            core.update(|s| {
                s.desktop = Desktop {
                    phase: DesktopPhase::Starting,
                    takeover: false,
                    ..Desktop::default()
                };
                s.failure = None;
            });
            let job_core = core.clone();
            let task = tokio::spawn(async move {
                job_core.desktop_flow(c, sink, generation, rx).await;
            });
            *core.desktop_job.lock().await = Some(DesktopJob { cancel: tx, task });
            Ok(())
        })
        .await
    }
    async fn resume_desktop_watch_only(
        self: &Arc<Self>,
        c: Arc<Connected>,
        connection_generation: u64,
    ) {
        let mut slot = self.desktop_job.lock().await;
        if self.generation.load(Ordering::SeqCst) != connection_generation
            || !self.desktop_wanted.load(Ordering::SeqCst)
        {
            return;
        }
        let Some(sink) = lock(&self.media).clone() else {
            return;
        };
        // Reconnect MUST ALWAYS resume in watch-only mode; never auto-enable takeover.
        sink.set_takeover(false);
        if let Some(old) = slot.take() {
            self.await_desktop_stop(old).await;
        }
        if self.generation.load(Ordering::SeqCst) != connection_generation
            || !self.desktop_wanted.load(Ordering::SeqCst)
        {
            return;
        }
        let desktop_generation = self.desktop_generation.fetch_add(1, Ordering::SeqCst) + 1;
        let (tx, rx) = watch::channel(false);
        self.update(|s| {
            s.desktop = Desktop {
                phase: DesktopPhase::Starting,
                takeover: false,
                ..Desktop::default()
            };
            if s.failure
                .as_ref()
                .is_some_and(|f| matches!(f.code, FailureCode::Connection | FailureCode::Stream))
            {
                s.failure = None;
            }
        });
        let job_core = self.clone();
        let task = tokio::spawn(async move {
            job_core.desktop_flow(c, sink, desktop_generation, rx).await;
        });
        *slot = Some(DesktopJob { cancel: tx, task });
    }
    async fn desktop_flow(
        self: Arc<Self>,
        c: Arc<Connected>,
        sink: Arc<dyn MediaSink>,
        generation: u64,
        mut cancel: watch::Receiver<bool>,
    ) {
        let work = async {
            let (mut client, info, source) = tokio::time::timeout(Duration::from_secs(30), async {
                let client = self.client(&c).await?;
                let (info, source) = tokio::try_join!(client.info(), client.desktop_size())?;
                Ok::<_, AppError>((client, info, source))
            })
            .await
            .map_err(|_| {
                AppError::Stream(kite_stream::StreamError::Protocol(
                    "desktop discovery timed out".into(),
                ))
            })??;
            let config = StreamConfig::for_desktop(source, |format| sink.supports(format))?;
            self.desktop_update(generation, |s| {
                s.desktop.source_width = source.width;
                s.desktop.source_height = source.height;
                s.desktop.width = config.width;
                s.desktop.height = config.height;
                s.desktop.fps = config.fps;
            });
            if !info.paired {
                let pin = new_pin()?;
                *lock(&self.pending_pair) = Some(PendingPair {
                    client: client.clone(),
                    pin: pin.clone(),
                    generation,
                });
                self.desktop_update(generation, |s| {
                    s.desktop.phase = DesktopPhase::Pairing;
                    s.desktop.pin = Some(pin.clone());
                    s.desktop.pairing_name = Some(client.pairing_name().to_owned());
                });
                client = client.pair(&pin).await?;
                let cert_pem = client.certificate_pem()?;
                self.persister.mutate_hosts_sync(&self.store, |store| {
                    let mut next = store.data().clone();
                    next.paired_servers.insert(
                        c.host.id.clone(),
                        PairedServer {
                            certificate_pem: cert_pem,
                        },
                    );
                    store.commit(next)?;
                    Ok(())
                })?;
            }
            *lock(&self.pending_pair) = None;
            self.desktop_update(generation, |s| {
                s.desktop.phase = DesktopPhase::Starting;
                s.desktop.pin = None;
            });
            let launch = tokio::time::timeout(Duration::from_secs(20), async {
                // Pairing can take minutes and replaces the pinned certificate.
                // Only reuse discovery from this attempt if no pairing intervened.
                if info.paired {
                    client.launch_discovered_desktop(config, info).await
                } else {
                    client.launch_desktop(config).await
                }
            })
            .await
            .map_err(|_| {
                AppError::Stream(kite_stream::StreamError::Protocol(
                    "desktop launch timed out".into(),
                ))
            })??;
            Ok::<_, AppError>((launch, config))
        };
        let launch = tokio::select! {result=work=>result,_=cancel.changed()=>return};
        let (launch, config) = match launch {
            Ok(v) => v,
            Err(e) => {
                self.desktop_error(generation, &e);
                return;
            }
        };
        if *cancel.borrow() {
            return;
        }
        let mut starting =
            tokio::task::spawn_blocking(move || NativeSession::connect(launch, config, sink));
        let setup_began = Instant::now();
        let mut setup_expired = false;
        let session = loop {
            tokio::select! {
                result=&mut starting=>break result,
                _=tokio::time::sleep(Duration::from_millis(50))=>{
                    if !setup_expired && setup_began.elapsed()>=Duration::from_secs(30) {
                        setup_expired=true;
                        self.desktop_error(generation,&AppError::Stream(kite_stream::StreamError::Protocol("desktop handshake timed out".into())));
                    }
                    if *cancel.borrow()||setup_expired {native::interrupt_pending();}
                }
            }
        };
        if setup_expired {
            if let Ok(Ok(session)) = session {
                let _ = tokio::task::spawn_blocking(move || session.stop()).await;
            }
            return;
        }
        let session = match session {
            Ok(Ok(v)) => v,
            Ok(Err(e)) => {
                if !*cancel.borrow() {
                    self.desktop_error(generation, &e.into());
                }
                return;
            }
            Err(_) => {
                self.desktop_error(
                    generation,
                    &AppError::State("stream worker interrupted".into()),
                );
                return;
            }
        };
        let began = std::time::Instant::now();
        let mut published = std::time::Instant::now() - Duration::from_secs(2);
        let mut last_rendered = 0;
        let mut last_frame = Instant::now();
        loop {
            if *cancel.borrow() {
                break;
            }
            let stats = session.stats();
            if stats.rendered != last_rendered {
                last_rendered = stats.rendered;
                last_frame = Instant::now();
            }
            if stats.terminated || stats.decoder_error != 0 {
                self.desktop_error(
                    generation,
                    &AppError::Stream(kite_stream::StreamError::Native {
                        stage: stats.stage,
                        code: if stats.decoder_error != 0 {
                            stats.decoder_error
                        } else {
                            stats.error
                        },
                    }),
                );
                break;
            }
            if began.elapsed() > Duration::from_secs(15) && stats.rendered == 0 {
                self.desktop_error(
                    generation,
                    &AppError::Stream(kite_stream::StreamError::Protocol(
                        "decoder did not render a video frame".into(),
                    )),
                );
                break;
            }
            if last_rendered > 0 && last_frame.elapsed() >= Duration::from_secs(10) {
                self.desktop_error(
                    generation,
                    &AppError::Stream(kite_stream::StreamError::Protocol(
                        "video stopped presenting frames".into(),
                    )),
                );
                break;
            }
            if published.elapsed() >= Duration::from_secs(2)
                || (stats.rendered > 0 && self.snapshot().desktop.phase != DesktopPhase::Streaming)
            {
                self.desktop_update(generation, |s| {
                    s.desktop.stage = stats.stage;
                    s.desktop.received = stats.received;
                    s.desktop.rendered = stats.rendered;
                    if stats.rendered > 0 {
                        s.desktop.phase = DesktopPhase::Streaming;
                        if s.failure
                            .as_ref()
                            .is_some_and(|f| f.code == FailureCode::Stream)
                        {
                            s.failure = None;
                        }
                    }
                });
                published = std::time::Instant::now();
            }
            tokio::select! {_=cancel.changed()=>{},_=tokio::time::sleep(Duration::from_millis(500))=>{}}
        }
        let _ = tokio::task::spawn_blocking(move || session.stop()).await;
    }
    fn desktop_update(&self, generation: u64, f: impl FnOnce(&mut Snapshot)) {
        if self.desktop_generation.load(Ordering::SeqCst) == generation {
            self.update(f);
        }
    }
    fn desktop_error(&self, generation: u64, error: &AppError) {
        if let Some(media) = lock(&self.media).as_ref() {
            media.set_takeover(false);
        }
        self.desktop_update(generation, |s| {
            s.desktop.phase = DesktopPhase::Failed;
            s.desktop.pin = None;
            s.desktop.takeover = false;
            s.failure = Some(describe(error));
        });
    }
    pub async fn approve_pairing(self: &Arc<Self>, pin: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let client = {
                let pair = lock(&core.pending_pair);
                let p = pair
                    .as_ref()
                    .ok_or_else(|| AppError::State("no pairing request".into()))?;
                if p.pin != pin || p.generation != core.desktop_generation.load(Ordering::SeqCst) {
                    return Err(AppError::State("pairing request expired".into()));
                }
                p.client.clone()
            };
            let result = client
                .approve_pin_from_saved_credentials(&pin)
                .await
                .map_err(AppError::from);
            if let Err(e) = &result {
                core.report(e);
            }
            result
        })
        .await
    }
    pub async fn set_takeover(self: &Arc<Self>, enabled: bool) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            if !enabled {
                if let Some(media) = lock(&core.media).clone() {
                    media.set_takeover(false);
                }
                core.update(|s| s.desktop.takeover = false);
                return Ok(());
            }
            if core.snapshot().desktop.phase != DesktopPhase::Streaming {
                return Err(AppError::State("desktop is not ready".into()));
            }
            let media = lock(&core.media)
                .clone()
                .ok_or_else(|| AppError::State("no media target".into()))?;
            media.set_takeover(enabled);
            core.update(|s| s.desktop.takeover = enabled);
            Ok(())
        })
        .await
    }
    pub async fn stop_desktop(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.desktop_operations.lock().await;
            core.desktop_wanted.store(false, Ordering::SeqCst);
            core.stop_desktop_inner(false).await;
            Ok(())
        })
        .await
    }
    async fn stop_desktop_inner(&self, preserve_intent: bool) {
        self.desktop_generation.fetch_add(1, Ordering::SeqCst);
        *lock(&self.pending_pair) = None;
        if preserve_intent {
            if let Some(media) = lock(&self.media).as_ref() {
                media.set_takeover(false);
            }
        } else {
            self.desktop_wanted.store(false, Ordering::SeqCst);
            if let Some(media) = lock(&self.media).take() {
                media.set_takeover(false);
            }
        }
        let job = self.desktop_job.lock().await.take();
        if let Some(job) = job {
            self.update(|s| {
                s.desktop.phase = DesktopPhase::Stopping;
                s.desktop.takeover = false;
            });
            self.await_desktop_stop(job).await;
        }
        let keep_resume = preserve_intent && self.desktop_wanted.load(Ordering::SeqCst);
        self.update(|s| {
            if keep_resume {
                s.desktop = Desktop {
                    phase: DesktopPhase::Starting,
                    takeover: false,
                    ..Desktop::default()
                };
            } else {
                s.desktop = Desktop::default();
            }
        });
    }
}

pub(crate) fn is_terminal_disabled(node: &serde_json::Value) -> bool {
    node["terminalBackend"].as_str() == Some("none")
        || (node["configurationApi"] == 2
            && node["configuration"]["terminal"]["executable"].is_null())
}

pub(crate) fn stream_endpoint(host: &Host) -> Endpoint {
    Endpoint::for_host(&host.host, host.stream_host.as_deref(), host.sunshine_port)
}

pub(crate) fn configured_host(host: &Host, node: &serde_json::Value) -> Result<Host, AppError> {
    let mut host = host.clone();
    if node["configurationApi"] != 2 {
        return Ok(host);
    }
    let configuration = &node["configuration"];
    let terminal_value = &configuration["terminal"]["executable"];
    if terminal_value.is_null() {
        host.terminal_path = None;
    } else {
        let terminal_path = terminal_value
            .as_str()
            .filter(|path| path.starts_with('/') && !path.chars().any(char::is_control))
            .ok_or_else(|| AppError::State("invalid host terminal configuration".into()))?;
        host.terminal_path = Some(terminal_path.into());
    }
    let sunshine = &configuration["sunshine"];
    if !sunshine.is_null() {
        host.sunshine_port = sunshine["port"]
            .as_u64()
            .and_then(|port| u16::try_from(port).ok())
            .filter(|port| (6..=65514).contains(port))
            .ok_or_else(|| AppError::State("invalid host Sunshine configuration".into()))?;
        host.stream_host = sunshine["address"].as_str().map(str::to_owned);
        if host
            .stream_host
            .as_ref()
            .is_some_and(|address| address.is_empty() || address.chars().any(char::is_control))
        {
            return Err(AppError::State("invalid host streaming address".into()));
        }
    }
    Ok(host)
}

fn describe(error: &AppError) -> Failure {
    let mut f = Failure {
        code: FailureCode::Connection,
        details: error.to_string().chars().take(2048).collect(),
        username: String::new(),
        trusted: String::new(),
        presented: String::new(),
    };
    match error {
        AppError::Composer(composer::Error::NodeUnavailable(_)) => f.code = FailureCode::HostNode,
        AppError::Ssh(SshError::HostKeyChanged { trusted, presented }) => {
            f.code = FailureCode::HostKeyChanged;
            f.trusted = trusted.clone();
            f.presented = presented.clone();
        }
        AppError::Ssh(SshError::AuthRejected(user)) => {
            f.code = FailureCode::Authentication;
            f.username = user.clone();
        }
        AppError::Ssh(SshError::UnauthorizedPeer { host, peer_ip }) => {
            f.code = FailureCode::Authentication;
            f.username = format!("{host} ({peer_ip})");
        }
        AppError::Ssh(SshError::InvalidKey(_)) => f.code = FailureCode::InvalidKey,
        AppError::TerminalProbe(kite_terminal::CheckError::NotFound) => {
            f.code = FailureCode::TerminalMissing
        }
        AppError::TerminalProbe(kite_terminal::CheckError::Unsupported { .. }) => {
            f.code = FailureCode::TerminalUnsupported
        }
        AppError::Store(_) => f.code = FailureCode::Storage,
        AppError::Api(_) | AppError::AgentProcess(_) => f.code = FailureCode::TerminalApi,
        AppError::Stream(_) => f.code = FailureCode::Stream,
        AppError::State(_) => f.code = FailureCode::InvalidConfiguration,
        _ => {}
    }
    f
}

async fn watch_client_runtime(
    weak: std::sync::Weak<AppCore>,
    conversation: ConversationKey,
    agent_key: AgentKey,
    mut observer: composer::ClientObserver,
    mut last_history: u64,
    generation: u64,
) {
    loop {
        let channel_open = observer.changed().await;
        if channel_open
            && observer.phase() == ResponseActivity::Responding
            && observer.revisions().1 == last_history
        {
            #[cfg(test)]
            let test_hook = weak
                .upgrade()
                .and_then(|core| lock(&core.runtime_watcher_hook).take());
            #[cfg(test)]
            if let Some(hook) = &test_hook {
                hook.entered_coalesce.notify_one();
            }
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_millis(33)) => {}
                _ = observer.wait_for_history_or_close(last_history) => {}
            }
            #[cfg(test)]
            if let Some(hook) = test_hook {
                hook.proceed_after_coalesce.notified().await;
            }
        }
        // Mark the watch value seen BEFORE taking the atomic snapshot so any
        // concurrent disconnect is either reflected in `snapshot()` or wakes
        // the next `changed().await`.
        let _ = observer.borrow_and_update();
        let Some(core) = weak.upgrade() else {
            break;
        };
        if core.generation.load(Ordering::SeqCst) != generation {
            break;
        }
        let (runtime, closed) = observer.snapshot();
        let history_rev = runtime.history_revision();
        let history_advanced = history_rev != last_history;
        last_history = history_rev;
        if !channel_open && !closed && !history_advanced {
            // Clean idle eviction / client drop without peer disconnect.
            break;
        }
        let bound = core.update_live(&conversation, |live| {
            if live.active_agent().is_none_or(|a| a.key != agent_key)
                || live.runtime_client_id != Some(observer.id())
            {
                return false;
            }
            if closed {
                live.composer.ready = false;
                live.composer.loading = false;
            }
            live.route(&runtime);
            if let Some(error) = &runtime.error {
                live.composer.details.clone_from(error);
            } else if live.composer.ready {
                live.composer.details.clear();
            }
            if history_advanced && (closed || !live.observes_persisted_history()) {
                live.history_wake.notify_one();
            }
            true
        });
        #[cfg(test)]
        if closed {
            let hook = lock(&core.watcher_close_exit_hook).take();
            if let Some((entered, proceed)) = hook {
                entered.notify_one();
                proceed.notified().await;
            }
        }
        if bound != Some(true) || closed || !channel_open {
            break;
        }
    }
}

fn require_prompt_ready(snapshot: &Snapshot, agent: &Agent) -> Result<(), AppError> {
    if agent.launch_pending
        || (snapshot.selected_agent.as_deref() == Some(&agent.terminal_id)
            && agent.agent.as_deref() == Some("codex")
            && !snapshot.composer.ready)
    {
        return Err(AppError::State("session is initializing".into()));
    }
    Ok(())
}

fn approval_id(agent: &Agent, raw: &str) -> String {
    format!("{}-{}-{}", agent_source(agent), agent.state_change_seq, raw)
}

fn approval_action(
    agent: &Agent,
    approval: &Approval,
    request: &str,
    choice: u32,
) -> Result<Vec<String>, AppError> {
    if request != approval_id(agent, &approval.id) {
        return Err(AppError::State(
            "approval changed; review the current request".into(),
        ));
    }
    approval
        .choices
        .get(choice as usize)
        .map(|c| c.keys.clone())
        .ok_or_else(|| AppError::State("invalid approval choice".into()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use tokio::io::AsyncReadExt;

    #[test]
    fn managed_host_configuration_overrides_old_client_service_settings() {
        let saved = Host {
            id: "existing-host".into(),
            host: "renamed-host".into(),
            port: 22,
            username: "user".into(),
            terminal_path: Some("/old/herdr".into()),
            stream_host: Some("former-host".into()),
            sunshine_port: 47989,
        };
        let status = serde_json::json!({"configurationApi":2,"configuration":{
            "terminal":{"executable":"/central/herdr-core"},
            "sunshine":{"address":null,"port":48123}
        }});
        let host = configured_host(&saved, &status).unwrap();
        assert_eq!(host.host, "renamed-host");
        assert_eq!(host.id, "existing-host");
        assert_eq!(host.terminal_path.as_deref(), Some("/central/herdr-core"));
        assert_eq!(host.sunshine_port, 48123);
        assert!(host.stream_host.is_none());
        assert_eq!(
            configured_host(&saved, &serde_json::json!({})).unwrap(),
            saved
        );
        let herdr_free = serde_json::json!({
            "configurationApi": 2,
            "terminalBackend": "none",
            "configuration": {
                "terminal": {"executable": null},
                "sunshine": null
            }
        });
        let free_host = configured_host(&saved, &herdr_free).unwrap();
        assert!(free_host.terminal_path.is_none());
        let bad_herdr = serde_json::json!({
            "configurationApi": 2,
            "configuration": {
                "terminal": {"executable": "relative/herdr-core"}
            }
        });
        assert!(configured_host(&saved, &bad_herdr).is_err());
    }
    struct Secrets {
        values: Mutex<BTreeMap<String, Vec<u8>>>,
        writes: AtomicU64,
    }
    impl SecretStorage for Secrets {
        fn read(&self, name: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(lock(&self.values).get(name).cloned())
        }
        fn write(&self, name: &str, value: &[u8]) -> Result<(), String> {
            lock(&self.values).insert(name.into(), value.to_vec());
            self.writes.fetch_add(1, Ordering::Relaxed);
            Ok(())
        }
    }
    struct NoObserver;
    impl Observer for NoObserver {
        fn changed(&self, _: Snapshot) {}
    }
    #[test]
    fn approval_cannot_cross_session_state_or_question() {
        let mut agent = Agent {
            subagents: None,
            subagents_error: false,
            launch_pending: false,
            interactive_ready: true,
            terminal_id: "t1".into(),
            name: None,
            agent: Some("claude".into()),
            title: None,
            agent_status: "blocked".into(),
            workspace_id: "hc".into(),
            tab_id: "hc:t1".into(),
            pane_id: "hc:t1".into(),
            cwd: None,
            revision: 1,
            state_change_seq: 10,
            agent_session: Some(kite_terminal::api::AgentSession {
                source: "kite:claude".into(),
                agent: "claude".into(),
                kind: "id".into(),
                value: "session-a".into(),
            }),
        };
        let a = kite_agent::terminal_choices(true, "claude", "Proceed?\n❯ 1. Yes\n 2. No").unwrap();
        let request = approval_id(&agent, &a.id);
        assert_eq!(approval_action(&agent, &a, &request, 0).unwrap(), ["Enter"]);
        assert!(approval_action(&agent, &a, &request, 9).is_err());
        agent.state_change_seq += 1;
        assert!(approval_action(&agent, &a, &request, 0).is_err());
        agent.state_change_seq -= 1;
        agent.agent_session.as_mut().unwrap().value = "session-b".into();
        assert!(approval_action(&agent, &a, &request, 0).is_err());
        agent.agent_session.as_mut().unwrap().value = "session-a".into();
        let b = kite_agent::terminal_choices(
            true,
            "claude",
            "Different permission. Proceed?\n❯ 1. Yes\n 2. No",
        )
        .unwrap();
        assert!(approval_action(&agent, &b, &request, 0).is_err());
    }

    #[tokio::test]
    async fn takeover_does_not_pause_agents_and_release_is_idempotent() {
        use std::sync::atomic::AtomicBool;
        struct Sink(AtomicBool);
        impl MediaSink for Sink {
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
            fn set_takeover(&self, v: bool) {
                self.0.store(v, Ordering::SeqCst);
            }
            fn stop(&self) {}
        }
        let (secrets, _) = fixture();
        let core = AppCore::new(secrets, Arc::new(NoObserver));
        core.set_takeover(false).await.unwrap();
        let sink = Arc::new(Sink(AtomicBool::new(false)));
        *lock(&core.media) = Some(sink.clone());
        core.update(|s| s.desktop.phase = DesktopPhase::Streaming);
        core.set_takeover(true).await.unwrap();
        assert!(sink.0.load(Ordering::SeqCst));
        assert!(lock(&core.paused_processes).is_empty());
        core.set_takeover(false).await.unwrap();
        core.set_takeover(false).await.unwrap();
        assert!(!sink.0.load(Ordering::SeqCst));
    }
    fn fixture() -> (Arc<Secrets>, kite_ssh::KeyPair) {
        let key = kite_ssh::generate_ed25519("fixture").unwrap();
        let secrets = Arc::new(Secrets {
            values: Mutex::new(BTreeMap::from([(
                "ssh-ed25519".into(),
                key.private_key_openssh.as_bytes().to_vec(),
            )])),
            writes: AtomicU64::new(0),
        });
        (secrets, key)
    }
    fn legacy() -> LegacyImport {
        LegacyImport {
            source: "android-m1".into(),
            host: None,
            trusted_keys: Vec::new(),
        }
    }

    #[tokio::test]
    async fn initialization_reuses_the_native_private_key_and_device_id_across_reopening() {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, key) = fixture();
        let core = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        core.initialize(dir.path().into(), "new-name".into(), legacy())
            .await
            .unwrap();
        assert_eq!(core.snapshot().key.unwrap().fingerprint, key.fingerprint);
        let device_id = core.snapshot().device_id;
        assert!(!device_id.is_empty());
        let next = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        next.initialize(dir.path().into(), "another-name".into(), legacy())
            .await
            .unwrap();
        assert_eq!(
            next.snapshot().key.unwrap().public_key,
            key.public_key_openssh
        );
        assert_eq!(next.snapshot().device_id, device_id);
        assert_eq!(secrets.writes.load(Ordering::Relaxed), 0);
    }
    #[tokio::test]
    async fn initialization_generates_missing_ssh_key_once_and_preserves_existing_trusted_keys() {
        let dir = tempfile::tempdir().unwrap();
        let trusted_host = kite_ssh::generate_ed25519("existing-host").unwrap();
        let existing_json = serde_json::json!({
            "version": 1,
            "hosts": [],
            "selected_host": null,
            "trusted_keys": {
                "lan.local:22": trusted_host.public_key_openssh
            },
            "paired_servers": {},
            "completed_imports": ["android-m1"],
            "device_id": "existing-device-id"
        });
        std::fs::write(
            dir.path().join("hosts.json"),
            serde_json::to_vec_pretty(&existing_json).unwrap(),
        )
        .unwrap();

        let secrets = Arc::new(Secrets {
            values: Mutex::new(BTreeMap::new()),
            writes: AtomicU64::new(0),
        });
        let core = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        core.initialize(dir.path().into(), "my-device".into(), legacy())
            .await
            .unwrap();
        let generated = core.snapshot().key.unwrap();
        assert_eq!(core.snapshot().device_id, "existing-device-id");
        assert_eq!(secrets.writes.load(Ordering::Relaxed), 1);

        let reopened = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        reopened
            .initialize(dir.path().into(), "my-device".into(), legacy())
            .await
            .unwrap();
        assert_eq!(
            reopened.snapshot().key.unwrap().public_key,
            generated.public_key
        );
        assert_eq!(reopened.snapshot().device_id, "existing-device-id");
        assert_eq!(secrets.writes.load(Ordering::Relaxed), 1);
        let store = Store::open(dir.path()).unwrap();
        assert_eq!(
            store
                .data()
                .trusted_keys
                .get("lan.local:22")
                .map(String::as_str),
            Some(trusted_host.public_key_openssh.as_str())
        );
    }
    #[tokio::test]
    async fn push_hints_persist_deduplicate_and_cannot_navigate_unknown_hosts_or_start_a_model() {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, key) = fixture();
        let core = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        let device_id = core.snapshot().device_id;
        core.save_host(Host {
            id: "host".into(),
            host: "127.0.0.1".into(),
            port: 22,
            username: "kite".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        })
        .await
        .unwrap();
        let id = format!("host/{}", "a".repeat(64));
        core.receive_push(
            id.clone(),
            kite_agent::notifications::Kind::Question,
            "session".into(),
            10,
        )
        .await
        .unwrap();
        core.receive_push(
            id.clone(),
            kite_agent::notifications::Kind::Question,
            "session".into(),
            10,
        )
        .await
        .unwrap();
        assert_eq!(core.notifications().len(), 1);
        assert!(
            core.notification_host(&format!("unknown/{}", "b".repeat(64)))
                .is_err()
        );
        assert!(core.load_notification(id.clone()).await.is_err());
        assert_eq!(core.snapshot().connection, ConnectionPhase::Disconnected);
        assert!(core.snapshot().selected_agent.is_none());
        core.acknowledge_notification(id, true, true).await.unwrap();
        let next = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        next.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        assert!(next.notifications()[0].read);
        assert!(next.notifications()[0].alerted);
        assert_eq!(next.snapshot().key.unwrap().fingerprint, key.fingerprint);
        assert_eq!(next.snapshot().device_id, device_id);
        assert_eq!(secrets.writes.load(Ordering::Relaxed), 0);
    }
    #[tokio::test]
    async fn broken_notification_document_preserves_bytes_and_does_not_block_normal_initialization()
    {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, key) = fixture();
        std::fs::write(
            dir.path().join("notifications.json"),
            b"broken-notification-data",
        )
        .unwrap();
        let core = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        assert!(core.snapshot().initialized);
        assert!(core.snapshot().notification_problem.is_some());
        assert!(core.snapshot().failure.is_none());
        assert_eq!(core.snapshot().key.unwrap().fingerprint, key.fingerprint);
        assert!(!core.snapshot().device_id.is_empty());
        assert_eq!(
            std::fs::read(dir.path().join("notifications.json")).unwrap(),
            b"broken-notification-data"
        );
    }
    #[tokio::test]
    async fn saving_profiles_keeps_the_selected_host_until_explicit_connection() {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, _) = fixture();
        let core = AppCore::with_auth(
            secrets.clone(),
            Arc::new(NoObserver),
            AuthRegistry::loopback_for_test(),
        );
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let first = Host {
            id: "first".into(),
            host: "127.0.0.1".into(),
            port: listener.local_addr().unwrap().port(),
            username: "kite".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        };
        core.save_host(first.clone()).await.unwrap();
        let mut second = first.clone();
        second.id = "second".into();
        core.save_host(second.clone()).await.unwrap();
        assert_eq!(core.snapshot().selected_host.as_deref(), Some("first"));
        second.sunshine_port = 48200;
        core.save_host(second).await.unwrap();
        assert_eq!(core.snapshot().hosts.len(), 2);
        assert_eq!(core.snapshot().selected_host.as_deref(), Some("first"));
        core.connect("second".into()).await.unwrap();
        core.disconnect().await.unwrap();
        let reopened = AppCore::new(secrets, Arc::new(NoObserver));
        reopened
            .initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        assert_eq!(reopened.snapshot().selected_host.as_deref(), Some("second"));
        assert_eq!(reopened.snapshot().hosts.len(), 2);
    }
    #[tokio::test]
    async fn a_corrupt_native_secret_is_not_silently_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, _) = fixture();
        lock(&secrets.values).insert("ssh-ed25519".into(), b"corrupt".to_vec());
        let core = AppCore::new(secrets.clone(), Arc::new(NoObserver));
        assert!(
            core.initialize(dir.path().into(), "new-name".into(), legacy())
                .await
                .is_err()
        );
        assert!(!core.snapshot().initialized);
        assert_eq!(secrets.writes.load(Ordering::Relaxed), 0);
        assert_eq!(
            lock(&secrets.values).get("ssh-ed25519").map(Vec::as_slice),
            Some(b"corrupt".as_slice())
        );
    }
    #[tokio::test]
    async fn non_kite_auth_host_awaits_trust_then_blocks_host_key_change_without_retrying() {
        use russh::keys::PrivateKey;
        use russh::server::{self, Auth};

        #[derive(Clone)]
        struct RejectAuthPeer;
        impl server::Handler for RejectAuthPeer {
            type Error = russh::Error;
            async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
                Ok(Auth::reject())
            }
        }

        let host_key_a = kite_ssh::generate_ed25519("host-a").unwrap();
        let cfg_a = Arc::new(server::Config {
            keys: vec![PrivateKey::from_openssh(&host_key_a.private_key_openssh).unwrap()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let cfg = cfg_a.clone();
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(cfg, socket, RejectAuthPeer).await {
                        let _ = session.await;
                    }
                });
            }
        });

        let dir = tempfile::tempdir().unwrap();
        let (secrets, _) = fixture();
        let core = AppCore::new(secrets, Arc::new(NoObserver));
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        let id = core
            .save_host(Host {
                id: "lan-host".into(),
                host: "127.0.0.1".into(),
                port,
                username: "kite".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            })
            .await
            .unwrap();

        // First connection to unknown host key enters AwaitingTrust (not Failed/UnauthorizedPeer).
        core.connect(id.clone()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.snapshot().connection != ConnectionPhase::AwaitingTrust {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("unknown host key should transition to AwaitingTrust");
        let pending = core.snapshot().pending_key.expect("pending_key present");
        assert_eq!(pending.host_id, id);
        assert_eq!(pending.fingerprint, host_key_a.fingerprint);

        // Trusting pins the key and reconnects; server rejects pubkey -> Failed(Authentication).
        core.trust_host(id.clone(), pending.fingerprint)
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.snapshot().connection != ConnectionPhase::Failed {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("rejected public key should transition to Failed");
        assert_eq!(
            core.snapshot().failure.unwrap().code,
            FailureCode::Authentication
        );
        assert!(lock(&core.desired_connection).is_none());

        // Replace pinned key with a different key and reconnect -> Failed(HostKeyChanged).
        let stale = kite_ssh::generate_ed25519("stale-host").unwrap();
        {
            let mut store = lock(&core.store);
            store
                .as_mut()
                .unwrap()
                .trust_host(&format!("127.0.0.1:{port}"), stale.public_key_openssh)
                .unwrap();
        }
        core.connect(id.clone()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while core.snapshot().connection != ConnectionPhase::Failed {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("changed host key should transition to Failed");
        let failure = core.snapshot().failure.unwrap();
        assert_eq!(failure.code, FailureCode::HostKeyChanged);
        assert_eq!(failure.trusted, stale.fingerprint);
        assert_eq!(failure.presented, host_key_a.fingerprint);
        assert!(lock(&core.desired_connection).is_none());

        // Forgetting clears trust and any stale HostKeyChanged failure while keeping the saved host.
        core.forget_host(id).await.unwrap();
        assert_eq!(core.snapshot().hosts.len(), 1);
        assert!(core.snapshot().failure.is_none());
        assert_eq!(core.snapshot().connection, ConnectionPhase::Disconnected);
        assert!(
            lock(&core.store)
                .as_ref()
                .unwrap()
                .data()
                .trusted_keys
                .is_empty()
        );
        server_task.abort();
    }
    #[tokio::test]
    async fn disconnect_cancels_a_pending_handshake_without_late_state_updates() {
        let dir = tempfile::tempdir().unwrap();
        let (secrets, _) = fixture();
        let core = AppCore::with_auth(
            secrets,
            Arc::new(NoObserver),
            AuthRegistry::loopback_for_test(),
        );
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let id = core
            .save_host(Host {
                id: "waiting".into(),
                host: "127.0.0.1".into(),
                port,
                username: "kite".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            })
            .await
            .unwrap();
        core.connect(id).await.unwrap();
        let (mut socket, _) = tokio::time::timeout(Duration::from_secs(2), listener.accept())
            .await
            .unwrap()
            .unwrap();
        core.disconnect().await.unwrap();
        let mut data = Vec::new();
        tokio::time::timeout(Duration::from_secs(2), socket.read_to_end(&mut data))
            .await
            .unwrap()
            .unwrap();
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(core.snapshot().connection, ConnectionPhase::Disconnected);
    }

    #[test]
    fn provider_scan_is_decoupled_from_idle_two_second_polls() {
        let now = Instant::now();
        let interval = PROVIDER_SCAN_INTERVAL;
        // Initial scan (no previous timestamp) runs immediately.
        assert!(should_scan_providers(
            false, None, now, false, false, false, interval
        ));
        // Within 120s on an idle host (no harness agents/sessions/pending starts), skip scan.
        assert!(!should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(2),
            false,
            false,
            false,
            interval
        ));
        assert!(!should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(119),
            false,
            false,
            false,
            interval
        ));
        // Periodic refresh triggers once interval elapses.
        assert!(should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(120),
            false,
            false,
            false,
            interval
        ));
        // Explicit force, active harness agents, pending starts, or unarchived harness sessions always scan.
        assert!(should_scan_providers(
            true,
            Some(now),
            now + Duration::from_secs(1),
            false,
            false,
            false,
            interval
        ));
        assert!(should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(1),
            true,
            false,
            false,
            interval
        ));
        assert!(should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(1),
            false,
            true,
            false,
            interval
        ));
        assert!(should_scan_providers(
            false,
            Some(now),
            now + Duration::from_secs(1),
            false,
            false,
            true,
            interval
        ));
    }

    #[test]
    fn provider_scan_invalidation_during_inflight_scan_keeps_cache_invalidated() {
        let mut state = ProviderScanState::default();
        let now = Instant::now();
        let started_gen = state.generation;
        // Session mutation invalidates while an older scan is in flight.
        state.invalidate();
        assert!(state.last_scan.is_none());
        // Older scan finishing must not overwrite last_scan and suppress the follow-up scan.
        state.finish_scan(started_gen, now, Vec::new());
        assert!(state.last_scan.is_none());
        // A scan started after invalidation updates last_scan normally.
        let next_gen = state.generation;
        state.finish_scan(next_gen, now, Vec::new());
        assert_eq!(state.last_scan, Some(now));
    }

    #[tokio::test]
    async fn same_host_client_dials_loopback_tunnel_and_honors_explicit_sunshine_address() {
        use russh::keys::PrivateKey;
        use russh::server::{self, Auth, Msg, Session as ServerSession};
        use russh::{Channel, ChannelId};

        struct State {
            node_reply: Mutex<serde_json::Value>,
            reject_direct_tcpip: AtomicBool,
            tunnels: Mutex<Vec<(String, u32)>>,
            requests: Mutex<Vec<String>>,
            bridge_cmds: Mutex<Vec<String>>,
        }

        struct Peer {
            state: Arc<State>,
            buffers: BTreeMap<ChannelId, Vec<u8>>,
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

            async fn channel_open_direct_tcpip(
                &mut self,
                channel: Channel<Msg>,
                host_to_connect: &str,
                port_to_connect: u32,
                _: &str,
                _: u32,
                reply: server::ChannelOpenHandle,
                _: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                if self.state.reject_direct_tcpip.load(Ordering::SeqCst) {
                    reply
                        .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                        .await;
                    return Ok(());
                }
                lock(&self.state.tunnels).push((host_to_connect.to_owned(), port_to_connect));
                self.buffers.insert(channel.id(), Vec::new());
                reply.accept().await;
                Ok(())
            }

            async fn exec_request(
                &mut self,
                channel: ChannelId,
                data: &[u8],
                session: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                let cmd = String::from_utf8_lossy(data).into_owned();
                session.channel_success(channel)?;
                if cmd.contains("api-version") {
                    let body = serde_json::to_vec(&*lock(&self.state.node_reply)).unwrap();
                    session.data(channel, body)?;
                    session.exit_status_request(channel, 0)?;
                    session.eof(channel)?;
                    session.close(channel)?;
                    return Ok(());
                }
                if cmd.starts_with("if command -v python3") {
                    lock(&self.state.bridge_cmds).push(cmd);
                    self.buffers.insert(channel, Vec::new());
                    return Ok(());
                }
                session.exit_status_request(channel, 1)?;
                session.eof(channel)?;
                session.close(channel)?;
                Ok(())
            }

            async fn data(
                &mut self,
                channel: ChannelId,
                data: &[u8],
                session: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                let Some(buf) = self.buffers.get_mut(&channel) else {
                    return Ok(());
                };
                buf.extend_from_slice(data);
                if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                    let req = String::from_utf8_lossy(buf).into_owned();
                    self.buffers.remove(&channel);
                    lock(&self.state.requests).push(req);
                    let xml = r#"<root status_code="200"><hostname>wen-mac-mini</hostname><appversion>7.1.431.-1</appversion><PairStatus>0</PairStatus></root>"#;
                    let reply = format!(
                        "HTTP/1.0 200 OK\r\nContent-Length: {}\r\n\r\n{xml}",
                        xml.len()
                    );
                    session.data(channel, reply.into_bytes())?;
                    session.eof(channel)?;
                    session.close(channel)?;
                }
                Ok(())
            }
        }

        let host_key = kite_ssh::generate_ed25519("tunnel-test").unwrap();
        let server_cfg = Arc::new(server::Config {
            keys: vec![PrivateKey::from_openssh(&host_key.private_key_openssh).unwrap()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let ssh_port = listener.local_addr().unwrap().port();
        let state = Arc::new(State {
            node_reply: Mutex::new(serde_json::json!({
                "api": 1,
                "backendProtocol": composer::BACKEND_PROTOCOL,
                "harnessApi": 2,
                "configurationApi": 2,
                "configuration": {
                    "terminal": {"executable": null},
                    "sunshine": {"address": null, "port": 47989}
                }
            })),
            reject_direct_tcpip: AtomicBool::new(false),
            tunnels: Mutex::new(Vec::new()),
            requests: Mutex::new(Vec::new()),
            bridge_cmds: Mutex::new(Vec::new()),
        });
        let accept_state = Arc::clone(&state);
        let server_task = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let cfg = Arc::clone(&server_cfg);
                let peer_state = Arc::clone(&accept_state);
                tokio::spawn(async move {
                    let peer = Peer {
                        state: peer_state,
                        buffers: BTreeMap::new(),
                    };
                    if let Ok(session) = server::run_stream(cfg, socket, peer).await {
                        let _ = session.await;
                    }
                });
            }
        });

        let dir = tempfile::tempdir().unwrap();
        let (secrets, _) = fixture();
        let core = AppCore::with_auth(
            secrets,
            Arc::new(NoObserver),
            AuthRegistry::loopback_for_test(),
        );
        core.initialize(dir.path().into(), "fixture".into(), legacy())
            .await
            .unwrap();

        let client_key = kite_ssh::generate_ed25519("client").unwrap();
        let ssh = Arc::new(
            Session::connect_with_auth(
                &Target {
                    host: "127.0.0.1".into(),
                    port: ssh_port,
                    username: "wenshiqi".into(),
                },
                &AuthRegistry::loopback_for_test(),
                &client_key.private_key_openssh,
                Some(&host_key.public_key_openssh),
            )
            .await
            .unwrap(),
        );

        let connected = Connected {
            machine: Some("wen-mac-mini".into()),
            generation: 1,
            host: Host {
                id: "mac-mini".into(),
                host: "wen-mac-mini".into(),
                port: ssh_port,
                username: "wenshiqi".into(),
                terminal_path: None,
                stream_host: Some("stale-host".into()),
                sunshine_port: 47989,
            },
            ssh: Arc::clone(&ssh),
            terminal: TerminalClient::None,
            version: None,
            path: None,
            capability: None,
            provider_scan: Mutex::new(ProviderScanState::default()),
        };

        // 1. Same-host (`sunshine.address: null`): SSH direct-tcpip dials 127.0.0.1,
        //    never the external hostname `wen-mac-mini`, while retaining `wen-mac-mini` for media.
        let same_host_client = core.client(&connected).await.unwrap();
        assert_eq!(same_host_client.tunnel_host(), "127.0.0.1");
        assert_eq!(same_host_client.media_host(), "wen-mac-mini");
        let info = same_host_client.info().await.unwrap();
        assert_eq!(info.name, "wen-mac-mini");
        assert_eq!(
            lock(&state.tunnels).as_slice(),
            &[("127.0.0.1".to_owned(), 47989)]
        );
        assert!(
            lock(&state.requests)[0].contains("Host: 127.0.0.1:47989\r\n"),
            "unexpected HTTP request: {}",
            lock(&state.requests)[0]
        );

        // 2. Tailscale SSH exec TCP-bridge fallback also dials 127.0.0.1 for same-host.
        state.reject_direct_tcpip.store(true, Ordering::SeqCst);
        let fallback_info = same_host_client.info().await.unwrap();
        assert_eq!(fallback_info.name, "wen-mac-mini");
        assert!(
            lock(&state.bridge_cmds)[0].contains("'127.0.0.1' '47989'"),
            "unexpected bridge command: {}",
            lock(&state.bridge_cmds)[0]
        );
        state.reject_direct_tcpip.store(false, Ordering::SeqCst);

        // 3. Explicit remote `sunshine.address`: SSH direct-tcpip and media both use the configured address.
        *lock(&state.node_reply) = serde_json::json!({
            "api": 1,
            "backendProtocol": composer::BACKEND_PROTOCOL,
            "harnessApi": 2,
            "configurationApi": 2,
            "configuration": {
                "terminal": {"executable": null},
                "sunshine": {"address": "192.168.50.20", "port": 48123}
            }
        });
        let remote_client = core.client(&connected).await.unwrap();
        assert_eq!(remote_client.tunnel_host(), "192.168.50.20");
        assert_eq!(remote_client.media_host(), "192.168.50.20");
        let remote_info = remote_client.info().await.unwrap();
        assert_eq!(remote_info.name, "wen-mac-mini");
        assert_eq!(
            lock(&state.tunnels).as_slice(),
            &[
                ("127.0.0.1".to_owned(), 47989),
                ("192.168.50.20".to_owned(), 48123),
            ]
        );
        assert!(
            lock(&state.requests)[2].contains("Host: 192.168.50.20:48123\r\n"),
            "unexpected HTTP request: {}",
            lock(&state.requests)[2]
        );

        // 4. Client::new rejects empty or control-character tunnel_host / media_host.
        let id = Arc::new(Identity::generate().unwrap());
        let dev = new_device_id().unwrap();
        for bad in [
            Endpoint {
                tunnel_host: String::new(),
                media_host: "wen-mac-mini".into(),
                port: 47989,
            },
            Endpoint {
                tunnel_host: "127.0.0.1".into(),
                media_host: String::new(),
                port: 47989,
            },
            Endpoint {
                tunnel_host: "127.0.0.1\r\n".into(),
                media_host: "wen-mac-mini".into(),
                port: 47989,
            },
            Endpoint {
                tunnel_host: "127.0.0.1".into(),
                media_host: "wen-mac-mini\n".into(),
                port: 47989,
            },
        ] {
            assert!(
                Client::new(Arc::clone(&ssh), bad, dev.clone(), Arc::clone(&id), None).is_err()
            );
        }

        let _ = ssh.close().await;
        server_task.abort();
    }

    #[cfg(feature = "host-node")]
    #[tokio::test]
    async fn same_host_launch_dials_loopback_tls_tunnel_while_returning_media_host_address() {
        use openssl::asn1::Asn1Time;
        use openssl::bn::BigNum;
        use openssl::hash::MessageDigest;
        use openssl::pkey::PKey;
        use openssl::rsa::Rsa;
        use openssl::ssl::{SslAcceptor, SslMethod};
        use openssl::x509::{X509, X509NameBuilder};
        use russh::keys::PrivateKey;
        use russh::server::{self, Auth, Msg, Session as ServerSession};
        use russh::{Channel, ChannelId};
        use std::io::{Read, Write};
        use tokio::io::AsyncWriteExt;

        // Build a self-signed server certificate matching Sunshine's GameStream TLS port.
        let rsa = Rsa::generate(2048).unwrap();
        let pkey = PKey::from_rsa(rsa).unwrap();
        let mut name = X509NameBuilder::new().unwrap();
        name.append_entry_by_text("CN", "Sunshine Test").unwrap();
        let name = name.build();
        let mut cert_builder = X509::builder().unwrap();
        cert_builder.set_version(2).unwrap();
        let serial = BigNum::from_u32(1).unwrap().to_asn1_integer().unwrap();
        cert_builder.set_serial_number(&serial).unwrap();
        cert_builder.set_subject_name(&name).unwrap();
        cert_builder.set_issuer_name(&name).unwrap();
        cert_builder.set_pubkey(&pkey).unwrap();
        cert_builder
            .set_not_before(&Asn1Time::days_from_now(0).unwrap())
            .unwrap();
        cert_builder
            .set_not_after(&Asn1Time::days_from_now(365).unwrap())
            .unwrap();
        cert_builder.sign(&pkey, MessageDigest::sha256()).unwrap();
        let cert = cert_builder.build();
        let cert_pem = String::from_utf8(cert.to_pem().unwrap()).unwrap();

        let mut acceptor = SslAcceptor::mozilla_intermediate(SslMethod::tls()).unwrap();
        acceptor.set_private_key(&pkey).unwrap();
        acceptor.set_certificate(&cert).unwrap();
        let acceptor = Arc::new(acceptor.build());

        let tls_listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let tls_port = tls_listener.local_addr().unwrap().port();
        let tls_requests = Arc::new(Mutex::new(Vec::<String>::new()));
        let tls_requests_srv = Arc::clone(&tls_requests);
        let tls_acceptor = Arc::clone(&acceptor);
        std::thread::spawn(move || {
            for stream in tls_listener.incoming().take(2) {
                let Ok(stream) = stream else { break };
                let Ok(mut tls) = tls_acceptor.accept(stream) else {
                    continue;
                };
                let mut req = Vec::new();
                let mut chunk = [0u8; 4096];
                while let Ok(n) = tls.read(&mut chunk) {
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&chunk[..n]);
                    if req.windows(4).any(|w| w == b"\r\n\r\n") {
                        break;
                    }
                }
                let text = String::from_utf8_lossy(&req).into_owned();
                let xml = if text.starts_with("GET /applist") {
                    r#"<root status_code="200"><App><AppTitle>Desktop</AppTitle><ID>881448767</ID></App></root>"#
                } else {
                    r#"<root status_code="200"><gamesession>1</gamesession><sessionUrl0>rtsp://10.0.0.5:48010</sessionUrl0></root>"#
                };
                tls_requests_srv.lock().unwrap().push(text);
                let reply = format!(
                    "HTTP/1.0 200 OK\r\nContent-Length: {}\r\n\r\n{xml}",
                    xml.len()
                );
                let _ = tls.write_all(reply.as_bytes());
                let _ = tls.flush();
                let _ = tls.shutdown();
            }
        });

        struct TlsBridgePeer {
            tls_port: u16,
            tunnels: Arc<Mutex<Vec<(String, u32)>>>,
            writers: BTreeMap<ChannelId, tokio::net::tcp::OwnedWriteHalf>,
        }

        impl server::Handler for TlsBridgePeer {
            type Error = russh::Error;

            async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
                Ok(Auth::Accept)
            }

            async fn channel_open_direct_tcpip(
                &mut self,
                channel: Channel<Msg>,
                host_to_connect: &str,
                port_to_connect: u32,
                _: &str,
                _: u32,
                reply: server::ChannelOpenHandle,
                session: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                lock(&self.tunnels).push((host_to_connect.to_owned(), port_to_connect));
                let upstream = tokio::net::TcpStream::connect(("127.0.0.1", self.tls_port))
                    .await
                    .unwrap();
                let (mut reader, writer) = upstream.into_split();
                let id = channel.id();
                self.writers.insert(id, writer);
                let handle = session.handle();
                reply.accept().await;
                tokio::spawn(async move {
                    let mut buf = [0u8; 4096];
                    loop {
                        match reader.read(&mut buf).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                if handle.data(id, buf[..n].to_vec()).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }
                    let _ = handle.eof(id).await;
                    let _ = handle.close(id).await;
                });
                Ok(())
            }

            async fn data(
                &mut self,
                channel: ChannelId,
                data: &[u8],
                _: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                if let Some(writer) = self.writers.get_mut(&channel) {
                    let _ = writer.write_all(data).await;
                }
                Ok(())
            }

            async fn channel_eof(
                &mut self,
                channel: ChannelId,
                _: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                if let Some(mut writer) = self.writers.remove(&channel) {
                    let _ = writer.shutdown().await;
                }
                Ok(())
            }
        }

        let host_key = kite_ssh::generate_ed25519("tls-tunnel-test").unwrap();
        let server_cfg = Arc::new(server::Config {
            keys: vec![PrivateKey::from_openssh(&host_key.private_key_openssh).unwrap()],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let ssh_port = listener.local_addr().unwrap().port();
        let tunnels = Arc::new(Mutex::new(Vec::new()));
        let tunnels_srv = Arc::clone(&tunnels);
        let server_task = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let cfg = Arc::clone(&server_cfg);
                let t = Arc::clone(&tunnels_srv);
                tokio::spawn(async move {
                    let peer = TlsBridgePeer {
                        tls_port,
                        tunnels: t,
                        writers: BTreeMap::new(),
                    };
                    if let Ok(session) = server::run_stream(cfg, socket, peer).await {
                        let _ = session.await;
                    }
                });
            }
        });

        let client_key = kite_ssh::generate_ed25519("tls-client").unwrap();
        let ssh = Arc::new(
            Session::connect_with_auth(
                &Target {
                    host: "127.0.0.1".into(),
                    port: ssh_port,
                    username: "wenshiqi".into(),
                },
                &AuthRegistry::loopback_for_test(),
                &client_key.private_key_openssh,
                Some(&host_key.public_key_openssh),
            )
            .await
            .unwrap(),
        );

        let host = Host {
            id: "lan-mac".into(),
            host: "10.0.0.5".into(),
            port: ssh_port,
            username: "wenshiqi".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        };
        let client = Client::new(
            Arc::clone(&ssh),
            stream_endpoint(&host),
            new_device_id().unwrap(),
            Arc::new(Identity::generate().unwrap()),
            Some(&cert_pem),
        )
        .unwrap();

        let launch = client
            .launch_discovered_desktop(
                StreamConfig {
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    bitrate: 20_000,
                },
                kite_stream::control::ServerInfo {
                    name: "lan-mac".into(),
                    app_version: "7.1.431.-1".into(),
                    gfe_version: "3.23.0.74".into(),
                    codec_modes: 1,
                    current_game: 0,
                    paired: true,
                },
            )
            .await
            .unwrap();

        // Both TLS control requests (/applist and /launch) dialed 127.0.0.1:47984 over SSH...
        assert_eq!(
            lock(&tunnels).as_slice(),
            &[
                ("127.0.0.1".to_owned(), 47984),
                ("127.0.0.1".to_owned(), 47984),
            ]
        );
        // ...while Launch.address preserved host.host (`10.0.0.5`) for direct Moonlight media!
        assert_eq!(launch.address, "10.0.0.5");
        {
            let seen_requests = tls_requests.lock().unwrap();
            assert_eq!(seen_requests.len(), 2);
            assert!(seen_requests[0].contains("Host: 127.0.0.1:47984\r\n"));
            assert!(seen_requests[1].contains("Host: 127.0.0.1:47984\r\n"));
        }

        let _ = ssh.close().await;
        server_task.abort();
    }
}
