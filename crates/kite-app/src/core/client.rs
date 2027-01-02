//! One client, independent host workspaces, and a single selected media surface.
use super::*;
use crate::resources::PLACEMENT_SAMPLE_MAX_AGE;
use crate::{ClipboardPlatform, RemoteClipboard};

struct WorkspaceObserver {
    client: std::sync::Weak<ClientCore>,
    host: Option<String>,
}
impl Observer for WorkspaceObserver {
    fn history_visible(&self) -> bool {
        self.client
            .upgrade()
            .is_some_and(|client| lock(&client.state).selected == self.host)
    }
    fn changed(&self, snapshot: Snapshot) {
        if let Some(client) = self.client.upgrade() {
            client.accept(self.host.clone(), snapshot);
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ControlRoomTelemetrySummary {
    pub available: bool,
    pub sampled_at_ms: u64,
    pub cpu_percent: Option<f64>,
    pub memory_used_bytes: u64,
    pub memory_total_bytes: u64,
    pub agent_memory_used_bytes: u64,
    pub agent_memory_limit_bytes: u64,
    pub memory_pressure: crate::resources::MemoryPressure,
    pub can_start_agents: bool,
    pub cpu_temp_c: Option<f64>,
    pub gpu_percent: Option<f64>,
    pub gpu_temp_c: Option<f64>,
    pub package_power_watts: Option<f64>,
    pub profile_label: Option<String>,
}

impl ControlRoomTelemetrySummary {
    fn from_resources(resources: &crate::resources::HostResources) -> Self {
        let point = resources.to_telemetry_point();
        Self {
            available: resources.available,
            sampled_at_ms: resources.sampled_at_ms,
            cpu_percent: resources.cpu_percent,
            memory_used_bytes: point.memory_used_bytes,
            memory_total_bytes: resources.memory_total_bytes,
            agent_memory_used_bytes: resources.agent_memory_used_bytes,
            agent_memory_limit_bytes: resources.agent_memory_limit_bytes,
            memory_pressure: resources.memory_pressure,
            can_start_agents: resources.can_start_agents,
            cpu_temp_c: resources.cpu_temp_c,
            gpu_percent: point.gpu_percent,
            gpu_temp_c: point.gpu_temp_c,
            package_power_watts: resources.package_power_watts,
            profile_label: point.profile_label,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct ControlRoomHostSummary {
    pub host_id: String,
    pub host_label: String,
    pub address: String,
    pub connection: ConnectionPhase,
    pub terminal_backend: TerminalBackendKind,
    pub active_sessions: u32,
    pub working_sessions: u32,
    pub blocked_sessions: u32,
    pub pending_action_count: u32,
    pub unread_count: u32,
    pub placement_score: Option<u32>,
    pub telemetry: Option<ControlRoomTelemetrySummary>,
    pub account_usage_status: HostAccountUsageStatus,
    pub providers_usage: Vec<AccountUsageRow>,
    pub usage_updated_ms: Option<i64>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ControlRoomSummary {
    pub connected_hosts: u32,
    pub total_hosts: u32,
    pub working_sessions: u32,
    pub blocked_sessions: u32,
    pub pending_action_count: u32,
    pub unread_count: u32,
    pub recommended_host_id: Option<String>,
    pub hosts: Vec<ControlRoomHostSummary>,
}

#[derive(Clone, Debug)]
struct CachedHostAccountUsage {
    usage: HostAccountUsage,
    updated_ms: i64,
}

fn merge_cached_account_usage(
    cache: &mut BTreeMap<String, CachedHostAccountUsage>,
    saved_hosts: &BTreeSet<String>,
    rows: &[HostAccountUsage],
    now_ms: i64,
) {
    use HostAccountUsageStatus::{Offline, Ready, Unavailable};

    cache.retain(|host_id, _| saved_hosts.contains(host_id));
    for row in rows {
        if !saved_hosts.contains(&row.host_id) {
            continue;
        }
        match row.status {
            Ready => {
                cache.insert(
                    row.host_id.clone(),
                    CachedHostAccountUsage {
                        usage: row.clone(),
                        updated_ms: now_ms,
                    },
                );
            }
            Unavailable => {
                if let Some(existing) = cache.get_mut(&row.host_id)
                    && !existing.usage.providers.is_empty()
                {
                    existing.usage.status = Unavailable;
                    for provider in &mut existing.usage.providers {
                        provider.usage.stale = true;
                    }
                } else {
                    cache.insert(
                        row.host_id.clone(),
                        CachedHostAccountUsage {
                            usage: row.clone(),
                            updated_ms: now_ms,
                        },
                    );
                }
            }
            Offline => {}
        }
    }
}

#[derive(Default)]
struct ClientState {
    revision: u64,
    notification_revision: u64,
    selected: Option<String>,
    base: Snapshot,
    workspaces: BTreeMap<String, Snapshot>,
    account_usage: BTreeMap<String, CachedHostAccountUsage>,
}

fn fold_privacy_mode(
    current: Option<PushPrivacyMode>,
    incoming: PushPrivacyMode,
) -> PushPrivacyMode {
    match (current, incoming) {
        (Some(PushPrivacyMode::Generic), _) | (_, PushPrivacyMode::Generic) => {
            PushPrivacyMode::Generic
        }
        (_, PushPrivacyMode::Labels) => PushPrivacyMode::Labels,
    }
}

fn recommended_session_host(
    workspaces: &BTreeMap<String, Snapshot>,
    now: Instant,
) -> Option<String> {
    workspaces
        .iter()
        .filter(|(_, state)| {
            state.connection == ConnectionPhase::Connected
                && !state.providers.is_empty()
                && state
                    .resources_observed_at
                    .is_some_and(|at| now.saturating_duration_since(at) <= PLACEMENT_SAMPLE_MAX_AGE)
        })
        .filter_map(|(host, state)| Some((state.host_resources.as_ref()?.placement_score()?, host)))
        .min()
        .map(|(_, host)| host.clone())
}

/// Shared persistence is serialized once; transport, polling, retries and conversation
/// state belong to each host. Changing selection never replaces a host's runtime.
pub struct ClientCore {
    base: Arc<AppCore>,
    observer: Arc<dyn Observer>,
    state: Mutex<ClientState>,
    runtimes: Mutex<BTreeMap<String, Arc<AppCore>>>,
    operations: AsyncMutex<()>,
    self_weak: std::sync::Weak<Self>,
}

type DescendantReleaseTarget = (String, String, Arc<AppCore>);
type DescendantReleasePlan = (Vec<DescendantReleaseTarget>, Option<AppError>);

impl ClientCore {
    pub fn new(secrets: Arc<dyn SecretStorage>, observer: Arc<dyn Observer>) -> Arc<Self> {
        Self::with_auth(secrets, observer, AuthRegistry::default())
    }

    pub fn with_auth(
        secrets: Arc<dyn SecretStorage>,
        observer: Arc<dyn Observer>,
        auth: AuthRegistry,
    ) -> Arc<Self> {
        Arc::new_cyclic(|weak| Self {
            base: AppCore::with_auth(
                secrets,
                Arc::new(WorkspaceObserver {
                    client: weak.clone(),
                    host: None,
                }),
                auth,
            ),
            observer,
            state: Mutex::new(ClientState::default()),
            runtimes: Mutex::new(BTreeMap::new()),
            operations: AsyncMutex::new(()),
            self_weak: weak.clone(),
        })
    }

    fn accept(&self, host: Option<String>, snapshot: Snapshot) {
        {
            let mut state = lock(&self.state);
            // A canceled workspace can still finish an observer call after removal.
            if host.as_ref().is_some_and(|id| self.base.host(id).is_err()) {
                return;
            }
            let previous = host
                .as_ref()
                .and_then(|id| state.workspaces.get(id))
                .unwrap_or(&state.base);
            if host.is_some()
                && snapshot.revision <= previous.revision
                && state.workspaces.contains_key(host.as_ref().unwrap())
            {
                return;
            }
            if snapshot.notification_revision != previous.notification_revision {
                state.notification_revision = state.notification_revision.wrapping_add(1);
            }
            if let Some(host) = host {
                state.workspaces.insert(host, snapshot);
            } else {
                if state.selected.is_none() {
                    state.selected = snapshot.selected_host.clone();
                }
                state.base = snapshot;
            }
            state.revision = state.revision.saturating_add(1);
        }
        self.observer.changed(self.snapshot());
    }

    fn publish(&self) {
        lock(&self.state).revision += 1;
        self.observer.changed(self.snapshot());
    }

    pub fn snapshot(&self) -> Snapshot {
        let (mut snapshot, recommended_host_id, cached_usage) = {
            let state = lock(&self.state);
            let mut snapshot = state
                .selected
                .as_ref()
                .and_then(|id| state.workspaces.get(id))
                .unwrap_or(&state.base)
                .clone();
            snapshot.selected_host = state.selected.clone();
            snapshot.revision = state.revision;
            snapshot.notification_revision = state.notification_revision;
            snapshot.workspace_session_sort = state.base.session_sort;
            if snapshot.key.is_none() {
                snapshot.key = state.base.key.clone();
            }
            let mut pending_actions: Vec<InboxPendingAction> = state
                .workspaces
                .values()
                .filter(|s| s.connection == ConnectionPhase::Connected)
                .flat_map(|s| s.pending_actions.iter().cloned())
                .collect();
            pending_actions.sort_by(|a, b| {
                b.updated_ms
                    .cmp(&a.updated_ms)
                    .then_with(|| a.host_id.cmp(&b.host_id))
                    .then_with(|| a.session_id.cmp(&b.session_id))
            });
            snapshot.pending_actions = pending_actions;
            snapshot.host_connections = state
                .workspaces
                .iter()
                .map(|(id, s)| HostConnection {
                    host_id: id.clone(),
                    machine: s.machine.clone(),
                    connection: s.connection,
                    connection_step: s.connection_step,
                    terminal_backend: s.terminal_backend,
                    failure: s.failure.clone(),
                    resources: s.host_resources.clone(),
                    sessions: s.sessions.clone(),
                    selected_session: s.selected_session.clone(),
                    providers: s.providers.clone(),
                    session_sort: s.session_sort,
                })
                .collect();
            let recommended = recommended_session_host(&state.workspaces, Instant::now());
            let cached_usage = state.account_usage.clone();
            (snapshot, recommended, cached_usage)
        };
        if let Some(store) = lock(&self.base.store).as_ref() {
            snapshot.hosts = store.data().hosts.clone();
            snapshot.device_id = store.data().device_id.clone();
        }
        let machines = lock(&self.base.session_book).machines.clone();
        let unread_by_session = lock(&self.base.notifications).unread_counts_by_session();
        let saved_host_ids: BTreeSet<&str> =
            snapshot.hosts.iter().map(|host| host.id.as_str()).collect();
        for action in &mut snapshot.pending_actions {
            action.host_label = notifications::resolve_host_label(
                &action.host_id,
                &snapshot.host_connections,
                &snapshot.hosts,
                &machines,
            );
        }
        snapshot.pending_action_count =
            snapshot.pending_actions.len().min(u32::MAX as usize) as u32;
        super::subagent_history::associate(&mut snapshot.host_connections, &snapshot.hosts);
        // Single source of truth for unread counts (U1–U3):
        // populate per-session unread_count strictly inside listable domain L
        // (saved host, present in catalog, archived == false, delegated_child == false).
        for workspace in &mut snapshot.host_connections {
            let host_saved = saved_host_ids.contains(workspace.host_id.as_str());
            for session in &mut workspace.sessions {
                session.unread_count =
                    if host_saved && !session.archived && !session.delegated_child {
                        unread_by_session
                            .get(&(workspace.host_id.clone(), session.id.clone()))
                            .copied()
                            .unwrap_or(0)
                    } else {
                        0
                    };
            }
        }
        snapshot.workspace_session_order =
            sessions::workspace_order(&snapshot.host_connections, snapshot.workspace_session_sort);
        if let Some(workspace) = snapshot
            .host_connections
            .iter()
            .find(|h| Some(&h.host_id) == snapshot.selected_host.as_ref())
        {
            snapshot.sessions.clone_from(&workspace.sessions);
        }
        let mut connected_hosts = 0u32;
        let mut total_working = 0u32;
        let mut total_blocked = 0u32;
        let mut total_unread = 0u32;
        let mut control_hosts = Vec::with_capacity(snapshot.hosts.len());
        for host in &snapshot.hosts {
            let workspace = snapshot
                .host_connections
                .iter()
                .find(|entry| entry.host_id == host.id);
            let connection = workspace
                .map(|entry| entry.connection)
                .unwrap_or(ConnectionPhase::Disconnected);
            let connected = connection == ConnectionPhase::Connected;
            if connected {
                connected_hosts = connected_hosts.saturating_add(1);
            }
            let terminal_backend = workspace
                .map(|entry| entry.terminal_backend)
                .unwrap_or(TerminalBackendKind::None);
            let host_label = notifications::resolve_host_label(
                &host.id,
                &snapshot.host_connections,
                &snapshot.hosts,
                &machines,
            );
            let (active_sessions, working_sessions, blocked_sessions) =
                if let Some(ws) = workspace.filter(|_| connected) {
                    let mut active = 0u32;
                    let mut working = 0u32;
                    let mut blocked = 0u32;
                    for session in &ws.sessions {
                        if session.archived || session.agent_id.is_none() {
                            continue;
                        }
                        active = active.saturating_add(1);
                        match session.status.as_str() {
                            "working" | "starting" => working = working.saturating_add(1),
                            "blocked" | "question" => blocked = blocked.saturating_add(1),
                            _ => {}
                        }
                    }
                    (active, working, blocked)
                } else {
                    (0, 0, 0)
                };
            total_working = total_working.saturating_add(working_sessions);
            total_blocked = total_blocked.saturating_add(blocked_sessions);
            let host_pending = snapshot
                .pending_actions
                .iter()
                .filter(|action| action.host_id == host.id)
                .count()
                .min(u32::MAX as usize) as u32;
            let host_unread = workspace
                .map(|ws| {
                    ws.sessions
                        .iter()
                        .fold(0u32, |acc, s| acc.saturating_add(s.unread_count))
                })
                .unwrap_or(0);
            total_unread = total_unread.saturating_add(host_unread);
            let resources = workspace
                .filter(|_| connected)
                .and_then(|entry| entry.resources.as_ref());
            let telemetry = resources.map(ControlRoomTelemetrySummary::from_resources);
            let placement_score =
                resources.and_then(crate::resources::HostResources::placement_score);
            let (account_usage_status, providers_usage, usage_updated_ms) =
                match cached_usage.get(&host.id) {
                    Some(cached) if connected => (
                        cached.usage.status,
                        cached.usage.providers.clone(),
                        Some(cached.updated_ms),
                    ),
                    Some(cached) => {
                        let mut providers = cached.usage.providers.clone();
                        for row in &mut providers {
                            row.usage.stale = true;
                        }
                        (
                            HostAccountUsageStatus::Offline,
                            providers,
                            Some(cached.updated_ms),
                        )
                    }
                    None => (
                        if connected {
                            HostAccountUsageStatus::Unavailable
                        } else {
                            HostAccountUsageStatus::Offline
                        },
                        Vec::new(),
                        None,
                    ),
                };
            control_hosts.push(ControlRoomHostSummary {
                host_id: host.id.clone(),
                host_label,
                address: host.address(),
                connection,
                terminal_backend,
                active_sessions,
                working_sessions,
                blocked_sessions,
                pending_action_count: host_pending,
                unread_count: host_unread,
                placement_score,
                telemetry,
                account_usage_status,
                providers_usage,
                usage_updated_ms,
            });
        }
        snapshot.unread_total = total_unread;
        snapshot.control_room = ControlRoomSummary {
            connected_hosts,
            total_hosts: snapshot.hosts.len().min(u32::MAX as usize) as u32,
            working_sessions: total_working,
            blocked_sessions: total_blocked,
            pending_action_count: snapshot.pending_action_count,
            unread_count: total_unread,
            recommended_host_id,
            hosts: control_hosts,
        };
        snapshot
    }

    fn runtime(&self, host: &str) -> Result<Arc<AppCore>, AppError> {
        // History readers can observe the saved host before base initialization
        // publishes its key and readiness. Do not freeze that partial state into
        // a workspace; conversation_since can serve the base snapshot meanwhile.
        if !lock(&self.base.state).snapshot.initialized {
            return Err(AppError::State("core is not initialized".into()));
        }
        self.base.host(host)?;
        let mut runtimes = lock(&self.runtimes);
        Ok(runtimes
            .entry(host.to_owned())
            .or_insert_with(|| {
                let core = AppCore::workspace(
                    &self.base,
                    host.to_owned(),
                    Arc::new(WorkspaceObserver {
                        client: self.self_weak.clone(),
                        host: Some(host.to_owned()),
                    }),
                );
                core.network_changed(self.base.network_available.load(Ordering::SeqCst));
                core
            })
            .clone())
    }

    fn selected(&self) -> Result<Arc<AppCore>, AppError> {
        let host = lock(&self.state)
            .selected
            .clone()
            .ok_or_else(|| AppError::State("host unavailable".into()))?;
        self.runtime(&host)
    }

    pub async fn initialize(
        self: &Arc<Self>,
        directory: PathBuf,
        device: String,
        legacy: LegacyImport,
    ) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.base.initialize(directory, device, legacy).await?;
        let connections = {
            let store = lock(&self.base.store);
            let store = store
                .as_ref()
                .ok_or_else(|| AppError::State("core is not initialized".into()))?;
            match store.read_document::<recovery::Connections>("connections") {
                Ok(Some(connections)) => connections,
                Ok(None) => recovery::Connections {
                    hosts: lock(&self.base.desired_connection)
                        .iter()
                        .cloned()
                        .collect(),
                },
                Err(error) => {
                    log::warn!("connection intents unavailable: {error}");
                    recovery::Connections::default()
                }
            }
        };
        *lock(&self.base.connection_intents) = connections
            .hosts
            .into_iter()
            .filter(|id| self.base.host(id).is_ok())
            .collect();
        let sort = lock(&self.base.store)
            .as_ref()
            .and_then(|store| {
                store
                    .read_document::<SessionSort>("workspace-sort")
                    .ok()
                    .flatten()
            })
            .unwrap_or_default();
        self.base.update(|s| s.session_sort = sort);
        for host in self.base.snapshot().hosts {
            self.runtime(&host.id)?;
        }
        Ok(())
    }

    async fn select_inner_for_generation(
        &self,
        host: &str,
        expected_gen: Option<u64>,
    ) -> Result<(), AppError> {
        let current = lock(&self.state).selected.clone();
        if current.as_deref() == Some(host) {
            return Ok(());
        }
        self.base.host(host)?;
        let old = current.and_then(|id| lock(&self.runtimes).get(&id).cloned());
        if let Some(old) = &old
            && old.has_active_desktop()
        {
            old.stop_desktop().await?;
        }
        if expected_gen.is_some_and(|expected| {
            self.base.selection_generation.load(Ordering::SeqCst) != expected
        }) {
            return Ok(());
        }
        let runtime = self.runtime(host)?;
        let hosts_dirty_seq = {
            let mut state = lock(&self.state);
            if expected_gen.is_some_and(|expected| {
                self.base.selection_generation.load(Ordering::SeqCst) != expected
            }) {
                return Ok(());
            }
            let mut store = lock(&self.base.store);
            let store = store
                .as_mut()
                .ok_or_else(|| AppError::State("core is not initialized".into()))?;
            let mut next = store.data().clone();
            next.selected_host = Some(host.to_owned());
            store.set_data_in_memory(next)?;
            let seq = self.base.persister.mark_hosts_dirty();
            state.selected = Some(host.to_owned());
            seq
        };
        if let Some(old) = old {
            old.cancel_selected_history_source();
            old.workspace_wake.notify_one();
        }
        self.publish();
        if runtime.connection().is_ok()
            && expected_gen.is_none_or(|expected| {
                self.base.selection_generation.load(Ordering::SeqCst) == expected
            })
        {
            dispatch(async move {
                runtime.restart_history_source(runtime.generation.load(Ordering::SeqCst));
                Ok(())
            })
            .await?;
        }
        self.base
            .persister
            .flush_hosts_to(hosts_dirty_seq, self.base.store.clone())
            .await?;
        Ok(())
    }

    pub async fn select_host(&self, host: String) -> Result<(), AppError> {
        self.base.host(&host)?;
        let target_gen = self.base.bump_selection_generation();
        self.select_inner_for_generation(&host, Some(target_gen))
            .await
    }

    pub async fn connect(&self, host: String) -> Result<(), AppError> {
        let target_gen = self.base.bump_selection_generation();
        let _guard = self.operations.lock().await;
        self.select_inner_for_generation(&host, Some(target_gen))
            .await?;
        let runtime = self.runtime(&host)?;
        if !matches!(
            runtime.snapshot().connection,
            ConnectionPhase::Disconnected | ConnectionPhase::Failed
        ) {
            return Ok(());
        }
        runtime.connect(host).await
    }

    pub async fn restore_connection(&self) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        let hosts = lock(&self.base.connection_intents).clone();
        let mut first_error = None;
        for host in hosts {
            let runtime = match self.runtime(&host) {
                Ok(runtime) => runtime,
                Err(error) => {
                    if first_error.is_none() {
                        first_error = Some(error);
                    }
                    continue;
                }
            };
            if matches!(
                runtime.snapshot().connection,
                ConnectionPhase::Disconnected | ConnectionPhase::Failed
            ) {
                *lock(&runtime.desired_connection) = Some(host);
                if let Err(error) = runtime.restore_connection().await
                    && first_error.is_none()
                {
                    first_error = Some(error);
                }
            }
        }
        match first_error {
            Some(error) => Err(error),
            None => Ok(()),
        }
    }

    pub fn network_changed(&self, available: bool) {
        self.base.network_changed(available);
        for runtime in lock(&self.runtimes).values() {
            runtime.network_changed(available);
        }
    }

    pub async fn save_host(&self, host: Host) -> Result<String, AppError> {
        let _guard = self.operations.lock().await;
        let runtime = if host.id.is_empty() || self.base.host(&host.id).is_err() {
            self.base.clone()
        } else {
            self.runtime(&host.id)?
        };
        let id = runtime.save_host(host).await?;
        if lock(&self.state).selected.is_none() {
            lock(&self.state).selected = Some(id.clone());
        }
        self.runtime(&id)?;
        self.publish();
        Ok(id)
    }

    pub async fn disconnect(&self) -> Result<(), AppError> {
        let host = lock(&self.state)
            .selected
            .clone()
            .ok_or_else(|| AppError::State("host unavailable".into()))?;
        self.disconnect_host(host).await
    }

    pub async fn disconnect_host(&self, host: String) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.runtime(&host)?.disconnect().await
    }

    pub async fn disconnect_all(&self) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        let mut hosts = lock(&self.base.connection_intents).clone();
        hosts.extend(lock(&self.runtimes).keys().cloned());
        for host in hosts {
            self.runtime(&host)?.disconnect().await?;
        }
        Ok(())
    }

    /// Flush caches and close active transports for process exit without
    /// clearing persisted connection intents.
    pub async fn shutdown(&self) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        let runtimes: Vec<_> = lock(&self.runtimes).values().cloned().collect();
        for runtime in runtimes {
            runtime.shutdown().await?;
        }
        Ok(())
    }

    pub async fn trust_host(&self, host: String, fingerprint: String) -> Result<(), AppError> {
        self.runtime(&host)?.trust_host(host, fingerprint).await
    }

    pub async fn forget_host(&self, host: String) -> Result<(), AppError> {
        self.runtime(&host)?.forget_host(host).await
    }

    /// Remove a saved target. Forgetting only its trust/pairing remains a separate command.
    pub async fn remove_host(&self, host: String) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.runtime(&host)?.forget_host(host.clone()).await?;
        let selected = self
            .base
            .persister
            .mutate_hosts_sync(&self.base.store, |store| {
                let mut next = store.data().clone();
                next.hosts.retain(|saved| saved.id != host);
                if next.selected_host.as_deref() == Some(&host) {
                    next.selected_host = next.hosts.first().map(|saved| saved.id.clone());
                }
                let selected = next.selected_host.clone();
                store.commit(next)?;
                Ok(selected)
            })?;
        let removed = lock(&self.runtimes).remove(&host);
        {
            let mut book = lock(&self.base.session_book);
            book.pending_archive_overrides
                .retain(|(h, _), _| h != &host);
            book.record_revisions.remove(&host);
        }
        {
            let mut locks = lock(&self.base.archive_locks);
            locks.retain(|(h, _), arc| h != &host || Arc::strong_count(arc) > 1);
        }
        {
            let mut state = lock(&self.state);
            state.workspaces.remove(&host);
            state.account_usage.remove(&host);
            if state.selected.as_deref() == Some(&host) {
                state.selected = selected;
            }
        }
        drop(removed);
        // Prune removed host's notices and cursors & bump notification_revision (§2.2).
        let _ = self.base.prune_host_notices(&host);
        self.base.sync_store();
        self.publish();
        Ok(())
    }

    // Base notices already have the cached machine / saved host fallback. Only
    // overlay live names here. Building a whole workspace snapshot for labels
    // also associates every descendant and sorts every session on the UI path.
    fn apply_live_labels(&self, notices: &mut [AgentNotice]) {
        let state = lock(&self.state);
        for item in notices {
            if let Some(machine) = state
                .workspaces
                .get(&item.host_id)
                .and_then(|s| s.machine.as_deref())
                .filter(|m| !m.trim().is_empty())
            {
                item.host_label = machine.chars().take(256).collect();
            }
        }
    }

    fn enrich_notice(&self, mut notice: AgentNotice) -> AgentNotice {
        self.apply_live_labels(std::slice::from_mut(&mut notice));
        notice
    }

    pub fn notifications(&self) -> Vec<AgentNotice> {
        let mut notices = self.base.notifications();
        self.apply_live_labels(&mut notices);
        notices
    }
    pub fn notification_host(&self, id: &str) -> Result<String, AppError> {
        self.base.notification_host(id)
    }
    pub async fn load_notification(&self, id: String) -> Result<AgentNotice, AppError> {
        let notice = self
            .runtime(&self.notification_host(&id)?)?
            .load_notification(id)
            .await?;
        Ok(self.enrich_notice(notice))
    }
    pub async fn receive_push(
        &self,
        id: String,
        kind: crate::AgentNoticeKind,
        session: String,
        created_ms: i64,
    ) -> Result<AgentNotice, AppError> {
        let notice = self
            .base
            .receive_push(id, kind, session, created_ms)
            .await?;
        Ok(self.enrich_notice(notice))
    }
    pub async fn receive_push_payload(
        &self,
        payload_json: String,
    ) -> Result<AgentNotice, AppError> {
        let notice = self.base.receive_push_payload(payload_json).await?;
        Ok(self.enrich_notice(notice))
    }
    pub async fn acknowledge_notification(
        &self,
        id: String,
        read: bool,
        alerted: bool,
    ) -> Result<(), AppError> {
        self.base.acknowledge_notification(id, read, alerted).await
    }
    pub async fn acknowledge_notifications(
        &self,
        read_ids: Vec<String>,
        alerted_ids: Vec<String>,
    ) -> Result<(), AppError> {
        self.base
            .acknowledge_notifications(read_ids, alerted_ids)
            .await
    }
    pub async fn mark_all_notifications_read(&self) -> Result<(), AppError> {
        self.base.mark_all_notifications_read().await
    }
    pub async fn mark_session_notifications_read(
        &self,
        host_id: String,
        session_id: String,
    ) -> Result<(), AppError> {
        self.base
            .mark_session_notifications_read(host_id, session_id)
            .await
    }
    pub async fn set_viewing(
        &self,
        host_id: String,
        session_id: String,
        visible: bool,
    ) -> Result<(), AppError> {
        self.base.set_viewing(host_id, session_id, visible).await
    }
    pub async fn rename_session(
        &self,
        host: String,
        id: String,
        title: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.rename_session(id, title).await
    }
    pub async fn register_push(
        &self,
        device: String,
        token: Option<String>,
        project: String,
    ) -> Result<bool, AppError> {
        let runtimes: Vec<_> = lock(&self.runtimes)
            .values()
            .filter(|core| core.snapshot().connection == ConnectionPhase::Connected)
            .cloned()
            .collect();
        let mut configured = !runtimes.is_empty();
        let mut failure = None;
        for core in runtimes {
            match core
                .register_push(device.clone(), token.clone(), project.clone())
                .await
            {
                Ok(ready) => configured &= ready,
                Err(error) => {
                    configured = false;
                    failure = Some(error);
                }
            }
        }
        if let Some(error) = failure {
            Err(error)
        } else {
            Ok(configured)
        }
    }
    pub async fn register_push_channel(
        &self,
        request: PushRegistrationRequest,
    ) -> Result<PushRegistrationStatus, AppError> {
        // Validate eagerly before contacting any host.
        notifications::build_push_register_payload("validate", &request)?;
        let runtimes: Vec<_> = lock(&self.runtimes)
            .values()
            .filter(|core| core.snapshot().connection == ConnectionPhase::Connected)
            .cloned()
            .collect();
        let mut configured = !runtimes.is_empty();
        let mut registered = !runtimes.is_empty();
        let mut channel = request.channel;
        let mut privacy_mode: Option<PushPrivacyMode> = None;
        let mut failure = None;
        for core in runtimes {
            match core.register_push_channel(request.clone()).await {
                Ok(status) => {
                    configured &= status.configured;
                    registered &= status.registered;
                    channel = status.channel;
                    privacy_mode = Some(fold_privacy_mode(privacy_mode, status.privacy_mode));
                }
                Err(error) => {
                    configured = false;
                    registered = false;
                    failure = Some(error);
                }
            }
        }
        if let Some(error) = failure {
            Err(error)
        } else {
            Ok(PushRegistrationStatus {
                configured,
                registered,
                channel,
                privacy_mode: privacy_mode.unwrap_or(request.privacy_mode),
            })
        }
    }
    pub fn conversation_since(&self, context: &str, revision: u64) -> ConversationDelta {
        self.selected()
            .unwrap_or_else(|_| self.base.clone())
            .conversation_since(context, revision)
    }
    pub fn conversation_since_with_context(
        &self,
        context: &str,
        revision: u64,
    ) -> (ConversationDelta, SharedItems, bool) {
        self.selected()
            .unwrap_or_else(|_| self.base.clone())
            .conversation_since_with_context(context, revision)
    }

    pub async fn open_session(&self, host: String, id: String) -> Result<(), AppError> {
        self.runtime(&host)?.open_session(id).await
    }
    pub async fn open_workspace_session(&self, host: String, id: String) -> Result<(), AppError> {
        let runtime = self.runtime(&host)?;
        runtime
            .session_record(&host, &id)
            .ok_or_else(|| AppError::State("session unavailable".into()))?;
        let target_gen = self.base.bump_selection_generation();
        runtime.open_session_for_generation(id, target_gen).await?;
        self.select_inner_for_generation(&host, Some(target_gen))
            .await
    }
    pub fn recommend_session_host(&self) -> Option<String> {
        let state = lock(&self.state);
        recommended_session_host(&state.workspaces, Instant::now())
    }

    pub async fn refresh_session_host_recommendation(&self) -> Option<String> {
        let now = Instant::now();
        let stale = {
            let state = lock(&self.state);
            state
                .workspaces
                .iter()
                .filter_map(|(host, state)| {
                    if state.connection == ConnectionPhase::Connected
                        && !state.providers.is_empty()
                        && state.resources_observed_at.is_none_or(|at| {
                            now.saturating_duration_since(at) > PLACEMENT_SAMPLE_MAX_AGE
                        })
                    {
                        Some(host.clone())
                    } else {
                        None
                    }
                })
                .collect::<Vec<_>>()
        };
        let stale = {
            let runtimes = lock(&self.runtimes);
            stale
                .iter()
                .filter_map(|host| runtimes.get(host).cloned())
                .collect::<Vec<_>>()
        };
        let _ = dispatch(async move {
            for batch in stale.chunks(4) {
                let mut jobs = tokio::task::JoinSet::new();
                for runtime in batch {
                    let runtime = runtime.clone();
                    jobs.spawn(async move {
                        let _ = tokio::time::timeout(
                            Duration::from_secs(3),
                            runtime.refresh_resource_summary(),
                        )
                        .await;
                    });
                }
                while jobs.join_next().await.is_some() {}
            }
            Ok(())
        })
        .await;
        self.recommend_session_host()
    }
    pub async fn resume_session(&self, host: String, id: String) -> Result<(), AppError> {
        self.runtime(&host)?.resume_session(id).await
    }
    fn collect_descendant_release_targets(
        &self,
        snapshot: &Snapshot,
        host: &str,
        id: &str,
    ) -> DescendantReleasePlan {
        let children = super::subagent_history::descendants(
            &snapshot.host_connections,
            &snapshot.hosts,
            host,
            id,
        );
        let mut targets = Vec::new();
        let mut first_error = None;
        let mut notices_dirty_seq = None;
        for (child_host, child_id) in children {
            if let Some(seq) = self
                .base
                .clear_session_notices_in_memory(&child_host, &child_id)
            {
                notices_dirty_seq = Some(seq);
            }
            let Some(workspace) = snapshot
                .host_connections
                .iter()
                .find(|entry| entry.host_id == child_host)
            else {
                continue;
            };
            if workspace.connection != ConnectionPhase::Connected {
                continue;
            }
            let Some(session) = workspace
                .sessions
                .iter()
                .find(|record| record.id == child_id)
            else {
                continue;
            };
            if session.archived && session.agent_id.is_none() {
                continue;
            }
            match self.runtime(&child_host) {
                Ok(runtime) => targets.push((child_host, child_id, runtime)),
                Err(error) => {
                    log::warn!(
                        "failed to locate runtime for child session {child_host}/{child_id}: {error}"
                    );
                    if first_error.is_none() {
                        first_error = Some(error);
                    }
                }
            }
        }
        if let Some(seq) = notices_dirty_seq {
            let base = self.base.clone();
            spawn_background(async move {
                let _ = base.flush_notifications_to(seq).await;
            });
        }
        (targets, first_error)
    }

    async fn cascade_release_descendants(
        &self,
        snapshot: &Snapshot,
        host: &str,
        id: &str,
    ) -> Result<(), AppError> {
        let (targets, mut first_error) =
            self.collect_descendant_release_targets(snapshot, host, id);
        if targets.is_empty() {
            return match first_error {
                Some(error) => Err(error),
                None => Ok(()),
            };
        }
        let errors = dispatch(async move {
            let mut jobs = tokio::task::JoinSet::new();
            for (child_host, child_id, runtime) in targets {
                jobs.spawn(async move {
                    if let Err(error) = runtime.archive_and_release_session(child_id.clone()).await
                    {
                        log::warn!(
                            "failed to archive and release child session {child_host}/{child_id}: {error}"
                        );
                        return Some(error);
                    }
                    None
                });
            }
            let mut first = None;
            while let Some(res) = jobs.join_next().await {
                if let Ok(Some(err)) = res
                    && first.is_none()
                {
                    first = Some(err);
                }
            }
            Ok(first)
        })
        .await?;
        if first_error.is_none() {
            first_error = errors;
        }
        if let Some(error) = first_error {
            return Err(error);
        }
        Ok(())
    }

    fn spawn_cascade_release_descendants(&self, snapshot: &Snapshot, host: &str, id: &str) {
        let (targets, _) = self.collect_descendant_release_targets(snapshot, host, id);
        if targets.is_empty() {
            return;
        }
        spawn_background(async move {
            let mut jobs = tokio::task::JoinSet::new();
            for (child_host, child_id, runtime) in targets {
                jobs.spawn(async move {
                    if let Err(error) = runtime.archive_and_release_session(child_id.clone()).await
                    {
                        log::warn!(
                            "failed to archive and release child session {child_host}/{child_id}: {error}"
                        );
                    }
                });
            }
            while jobs.join_next().await.is_some() {}
        });
    }

    pub async fn archive_session(
        &self,
        host: String,
        id: String,
        archived: bool,
        preferred_next: Option<ConversationKey>,
    ) -> Result<(), AppError> {
        let runtime = self.runtime(&host)?;
        // Atomically capture `pre_premise` (`intent_gen`, `commit_seq`, `selected`) BEFORE
        // reading snapshot so any concurrent `open_workspace_session` (including same-generation
        // commits) wins via CAS / OCC premise check.
        let pre_premise = runtime.selection_premise();
        let pre_gen = pre_premise.intent_gen;
        let before_snapshot = self.snapshot();
        let is_active_host = before_snapshot.selected_host.as_deref() == Some(host.as_str());
        let record_opt = runtime.session_record(&host, &id);
        let is_selected_on_host = record_opt
            .as_ref()
            .is_some_and(|record| runtime.is_record_selected(&host, record));
        let is_selected_workspace = archived && is_active_host && is_selected_on_host;

        let chosen_next = if is_selected_workspace {
            let valid_preferred =
                preferred_next.filter(|candidate| {
                    if candidate.host == host && candidate.conversation == id {
                        return false;
                    }
                    if self.base.host(&candidate.host).is_err() {
                        return false;
                    }
                    let book = lock(&self.base.session_book);
                    let Some(record) = book.catalogs.get(&candidate.host).and_then(|records| {
                        records.iter().find(|r| r.id == candidate.conversation)
                    }) else {
                        return false;
                    };
                    let effective_archived = book
                        .pending_archive_overrides
                        .get(&(candidate.host.clone(), candidate.conversation.clone()))
                        .map(|ov| ov.archived)
                        .unwrap_or(record.archived);
                    !effective_archived && !record.is_delegated_child()
                });
            valid_preferred
                .or_else(|| sessions::next_workspace_session(&before_snapshot, &host, &id))
        } else {
            None
        };

        let (selection_action, cross_host_target) = if is_selected_workspace {
            match chosen_next {
                Some(next) if next.host == host => (
                    sessions::OptimisticSelectionAction::ForceLocalNext {
                        target: Some(next.conversation),
                        expected_pre_gen: pre_gen,
                    },
                    None,
                ),
                Some(next) => (
                    // Advance this host's own remembered session while switching the active
                    // workspace to the chosen cross-host session inside the same archive flow.
                    sessions::OptimisticSelectionAction::AdvanceLocal {
                        expected_pre_gen: pre_gen,
                    },
                    Some(next),
                ),
                None => (
                    sessions::OptimisticSelectionAction::ForceLocalNext {
                        target: None,
                        expected_pre_gen: pre_gen,
                    },
                    None,
                ),
            }
        } else if archived && !is_active_host && is_selected_on_host {
            (
                sessions::OptimisticSelectionAction::AdvanceBackgroundLocal {
                    premise: pre_premise,
                },
                None,
            )
        } else {
            (sessions::OptimisticSelectionAction::Keep, None)
        };

        let plan = runtime
            .begin_optimistic_archive(id.clone(), archived, selection_action)
            .await?;

        let mut expected_selection_gen = plan.post_selection_gen;
        let mut attempted_host_switch = false;
        if plan.actually_switched_local
            && let Some(next) = cross_host_target
            && let Ok(target_runtime) = self.runtime(&next.host)
        {
            // Only switch across hosts if no newer user selection intervened after `begin_optimistic_archive`.
            let switch_gen = plan.post_selection_gen.wrapping_add(1);
            if self
                .base
                .selection_generation
                .compare_exchange(
                    plan.post_selection_gen,
                    switch_gen,
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                )
                .is_ok()
            {
                // Generation has already advanced to `switch_gen`; keep `expected_selection_gen`
                // aligned even if the subsequent cross-host open/select call fails partway.
                expected_selection_gen = switch_gen;
                if target_runtime
                    .open_session_for_generation(next.conversation.clone(), switch_gen)
                    .await
                    .is_ok()
                {
                    attempted_host_switch = true;
                    let _ = self
                        .select_inner_for_generation(&next.host, Some(switch_gen))
                        .await;
                }
            }
        }

        match runtime
            .finish_optimistic_archive(plan, id.clone(), archived, expected_selection_gen)
            .await
        {
            Ok(()) => {
                if archived {
                    self.spawn_cascade_release_descendants(&before_snapshot, &host, &id);
                }
                Ok(())
            }
            Err((error, restored_local_selection)) => {
                if restored_local_selection
                    && attempted_host_switch
                    && self.base.selection_generation.load(Ordering::SeqCst)
                        == expected_selection_gen
                {
                    let _ = self
                        .select_inner_for_generation(&host, Some(expected_selection_gen))
                        .await;
                }
                Err(error)
            }
        }
    }
    pub async fn create_session(
        &self,
        host: String,
        provider: String,
        cwd: String,
        title: String,
    ) -> Result<(), AppError> {
        // Capture selection intent BEFORE waiting on `operations` or remote creation RPC
        // so a concurrent `open_workspace_session(B)` always wins.
        let intent_gen = self.base.bump_selection_generation();
        let _guard = self.operations.lock().await;
        self.select_inner_for_generation(&host, Some(intent_gen))
            .await?;
        self.runtime(&host)?
            .create_session_for_generation(provider, cwd, title, intent_gen)
            .await
    }
    pub async fn prepare_session_handoff(
        &self,
        host: String,
        session_id: String,
    ) -> Result<SessionHandoffBrief, AppError> {
        let mut brief = self
            .runtime(&host)?
            .prepare_session_handoff(host.clone(), session_id)
            .await?;
        let snapshot = self.snapshot();
        let machines = lock(&self.base.session_book).machines.clone();
        brief.source_host_label = notifications::resolve_host_label(
            &host,
            &snapshot.host_connections,
            &snapshot.hosts,
            &machines,
        );
        Ok(brief)
    }
    pub async fn execute_session_handoff(
        &self,
        request: ExecuteSessionHandoffRequest,
    ) -> Result<SessionHandoffResult, AppError> {
        let (target_cwd, requested_title) = session_handoff::validate_execute_request(&request)?;
        let intent_gen = self.base.bump_selection_generation();
        let _guard = self.operations.lock().await;
        self.base.host(&request.source_host_id)?;
        let target_runtime = self.runtime(&request.target_host_id)?;
        let target_snapshot = target_runtime.snapshot();
        if target_snapshot.connection != ConnectionPhase::Connected {
            return Err(AppError::State("target host is not connected".into()));
        }
        if !target_snapshot
            .providers
            .iter()
            .any(|p| p.id == request.target_provider)
        {
            return Err(AppError::State(
                "target provider unavailable on selected host".into(),
            ));
        }

        let snapshot = self.snapshot();
        let machines = lock(&self.base.session_book).machines.clone();
        let source_session = snapshot
            .host_connections
            .iter()
            .find(|ws| ws.host_id == request.source_host_id)
            .and_then(|ws| {
                ws.sessions
                    .iter()
                    .find(|s| s.id == request.source_session_id)
            });
        let source_record = self
            .runtime(&request.source_host_id)
            .ok()
            .and_then(|rt| rt.session_record(&request.source_host_id, &request.source_session_id));
        let from_provider = source_session
            .map(|s| s.provider.clone())
            .or_else(|| source_record.as_ref().map(|r| r.provider.clone()))
            .unwrap_or_else(|| "unknown".into());
        let source_title = source_session
            .map(|s| s.title.as_str())
            .or_else(|| source_record.as_ref().map(|r| r.title.as_str()))
            .map(|t| session_handoff::sanitize_single_line(t, 256))
            .filter(|t| !t.is_empty());
        let from_machine = snapshot
            .host_connections
            .iter()
            .find(|ws| ws.host_id == request.source_host_id)
            .and_then(|ws| ws.machine.clone())
            .or_else(|| machines.get(&request.source_host_id).cloned())
            .or_else(|| {
                let label = notifications::resolve_host_label(
                    &request.source_host_id,
                    &snapshot.host_connections,
                    &snapshot.hosts,
                    &machines,
                );
                (!label.is_empty()).then_some(label)
            });
        let origin = SessionHandoffOrigin {
            from_host_id: Some(request.source_host_id.clone()),
            from_machine,
            from_session_id: request.source_session_id.clone(),
            from_provider,
            from_title: source_title.clone(),
            handed_off_at_ms: kite_agent::usage::now_ms(),
        };
        let title = requested_title.or(source_title).unwrap_or_default();

        self.select_inner_for_generation(&request.target_host_id, Some(intent_gen))
            .await?;
        let new_session_id = target_runtime
            .create_session_with_handoff_for_generation(
                request.target_provider.clone(),
                target_cwd.unwrap_or_default(),
                title,
                Some(origin),
                request.send_immediately,
                intent_gen,
            )
            .await?;

        if !request.send_immediately {
            return Ok(SessionHandoffResult {
                host_id: request.target_host_id,
                session_id: new_session_id,
                initial_draft: request.prompt,
                sent: false,
            });
        }

        if target_runtime.snapshot().selected_session.as_deref() != Some(new_session_id.as_str()) {
            return Err(AppError::State(
                "handoff target session is no longer selected".into(),
            ));
        }
        if providers::managed(&request.target_provider) {
            target_runtime.reload_composer().await?;
        }
        let target_snapshot = target_runtime.snapshot();
        let agent_id = target_snapshot
            .sessions
            .iter()
            .find(|s| s.id == new_session_id)
            .and_then(|s| s.agent_id.clone())
            .or_else(|| {
                (target_snapshot.selected_session.as_deref() == Some(new_session_id.as_str()))
                    .then(|| target_snapshot.selected_agent.clone())
                    .flatten()
            })
            .ok_or_else(|| {
                AppError::State("handoff target session did not attach an active agent".into())
            })?;
        // Single submission only: never retry or replay on transient disconnect.
        target_runtime
            .prompt_agent(agent_id, request.prompt)
            .await?;
        Ok(SessionHandoffResult {
            host_id: request.target_host_id,
            session_id: new_session_id,
            initial_draft: String::new(),
            sent: true,
        })
    }
    pub async fn delete_session(&self, host: String, id: String) -> Result<(), AppError> {
        let before = self.snapshot();
        self.runtime(&host)?
            .delete_session(host.clone(), id.clone())
            .await?;
        self.cascade_release_descendants(&before, &host, &id).await
    }
    pub async fn release_archived_sessions(
        &self,
        host: String,
    ) -> Result<SessionCleanup, AppError> {
        self.runtime(&host)?.release_archived_sessions(host).await
    }
    pub async fn set_agent_memory_limit(&self, host: String, bytes: u64) -> Result<(), AppError> {
        self.runtime(&host)?
            .set_agent_memory_limit(host, bytes)
            .await
    }
    pub async fn set_session_sort(&self, host: String, sort: SessionSort) -> Result<(), AppError> {
        self.runtime(&host)?.set_session_sort(sort).await
    }
    pub async fn set_workspace_sort(&self, sort: SessionSort) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        if let Some(store) = lock(&self.base.store).as_ref() {
            store.write_document("workspace-sort", &sort)?;
        }
        self.base.update(|s| s.session_sort = sort);
        for host in self.base.snapshot().hosts {
            self.runtime(&host.id)?.set_session_sort(sort).await?;
        }
        Ok(())
    }
}

impl Drop for ClientCore {
    fn drop(&mut self) {
        // Jobs retain their workspace while alive. Cancel them when the client owner leaves.
        for core in lock(&self.runtimes).values() {
            core.generation.fetch_add(1, Ordering::SeqCst);
            for job in [
                &core.connect_job,
                &core.recovery_job,
                &core.poll_job,
                &core.notification_job,
            ] {
                if let Some(job) = lock(job).take() {
                    job.abort();
                }
            }
            drop(lock(&core.state).live.drain());
            if let Ok(job) = core.desktop_job.try_lock()
                && let Some(job) = job.as_ref()
            {
                let _ = job.cancel.send(true);
            }
        }
    }
}

impl ClientCore {
    pub async fn ensure_agent(&self, host: String) -> Result<(), AppError> {
        self.runtime(&host)?.ensure_agent().await
    }
    pub async fn reload_composer(&self) -> Result<(), AppError> {
        self.selected()?.reload_composer().await
    }
    pub async fn refresh_account_usage(&self) -> Result<(), AppError> {
        self.selected()?.refresh_account_usage().await
    }
    pub async fn workspace_account_usage(&self) -> Result<Vec<HostAccountUsage>, AppError> {
        use HostAccountUsageStatus::{Offline, Ready, Unavailable};

        let snapshot = self.snapshot();
        let online: BTreeSet<_> = snapshot
            .host_connections
            .iter()
            .filter(|host| host.connection == ConnectionPhase::Connected)
            .map(|host| host.host_id.as_str())
            .collect();
        let mut rows = Vec::with_capacity(snapshot.hosts.len());
        let mut targets = Vec::new();
        {
            let runtimes = lock(&self.runtimes);
            for host in snapshot.hosts {
                let connected = online.contains(host.id.as_str());
                if connected && let Some(runtime) = runtimes.get(&host.id) {
                    targets.push((rows.len(), runtime.clone()));
                }
                rows.push(HostAccountUsage {
                    host_id: host.id,
                    host: host.host,
                    status: if connected { Unavailable } else { Offline },
                    providers: Vec::new(),
                });
            }
        }
        let rows = dispatch(async move {
            for batch in targets.chunks(4) {
                let mut jobs = tokio::task::JoinSet::new();
                for (index, runtime) in batch {
                    let (index, runtime) = (*index, runtime.clone());
                    jobs.spawn(async move {
                        let result = runtime.read_host_account_usage().await;
                        (index, result)
                    });
                }
                while let Some(result) = jobs.join_next().await {
                    if let Ok((index, Ok(providers))) = result {
                        rows[index].status = Ready;
                        rows[index].providers = providers;
                    }
                }
            }
            Ok(rows)
        })
        .await?;
        let now = kite_agent::usage::now_ms();
        let saved_hosts: BTreeSet<String> = lock(&self.base.store)
            .as_ref()
            .map(|store| {
                store
                    .data()
                    .hosts
                    .iter()
                    .map(|host| host.id.clone())
                    .collect()
            })
            .unwrap_or_default();
        {
            let mut state = lock(&self.state);
            merge_cached_account_usage(&mut state.account_usage, &saved_hosts, &rows, now);
        }
        self.publish();
        Ok(rows)
    }

    /// Refreshes telemetry and cached provider account usage across all connected
    /// hosts, updates `Snapshot.control_room`, and returns the fresh summary.
    pub async fn refresh_control_room(&self) -> Result<ControlRoomSummary, AppError> {
        let snapshot = self.snapshot();
        let connected: Vec<_> = {
            let runtimes = lock(&self.runtimes);
            snapshot
                .host_connections
                .iter()
                .filter(|host| host.connection == ConnectionPhase::Connected)
                .filter_map(|host| runtimes.get(&host.host_id).cloned())
                .collect()
        };
        dispatch(async move {
            for batch in connected.chunks(4) {
                let mut jobs = tokio::task::JoinSet::new();
                for runtime in batch {
                    let runtime = runtime.clone();
                    jobs.spawn(async move {
                        let _ = runtime.refresh_host_resources().await;
                    });
                }
                while jobs.join_next().await.is_some() {}
            }
            Ok(())
        })
        .await?;
        let _ = self.workspace_account_usage().await?;
        Ok(self.snapshot().control_room)
    }

    pub async fn standalone_settings(
        &self,
        update: Option<StandaloneDefaults>,
    ) -> Result<StandaloneSettings, AppError> {
        let mut settings = StandaloneSettings::local(self.base.standalone_defaults(update)?);
        // Prefer live choices. Editing never opens a host or provider.
        let runtimes: Vec<_> = lock(&self.runtimes)
            .iter()
            .map(|(id, core)| (id.clone(), core.clone()))
            .collect();
        for (host, core) in runtimes {
            // A busy installation is not an offline host. Wait for its snapshot
            // without holding the runtimes, store or state locks.
            let clients = core.chat_clients.lock().await;
            let state = lock(&core.state);
            for agent in &state.snapshot.agents {
                let Some(reference) = &agent.agent_session else {
                    continue;
                };
                let Some(provider) = settings
                    .providers
                    .iter_mut()
                    .find(|p| p.provider == reference.agent)
                else {
                    continue;
                };
                if let Some(client) = clients
                    .get(&AgentKey::new(&host, agent))
                    .filter(|c| !c.is_closed() && c.thread == reference.value)
                {
                    provider.add_models(client.models.iter().cloned());
                }
            }
        }
        settings.finish_catalog(&self.base);
        Ok(settings)
    }

    pub async fn list_worktrees(&self, host: String) -> Result<WorktreeInventory, AppError> {
        self.runtime(&host)?.list_worktrees(host).await
    }

    pub async fn create_worktree(
        &self,
        host: String,
        request: CreateWorktreeRequest,
    ) -> Result<Worktree, AppError> {
        self.runtime(&host)?.create_worktree(host, request).await
    }

    pub async fn remove_worktree(
        &self,
        host: String,
        path: String,
        force: bool,
    ) -> Result<(), AppError> {
        self.runtime(&host)?
            .remove_worktree(host, path, force)
            .await
    }
    pub async fn set_chat_model(
        &self,
        host: String,
        id: String,
        model: String,
        effort: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.set_chat_model(id, model, effort).await
    }
    pub async fn upload_attachment(
        &self,
        host: String,
        id: String,
        local_path: String,
        name: String,
        mime: String,
        retry_id: Option<String>,
    ) -> Result<(), AppError> {
        self.runtime(&host)?
            .upload_attachment(id, local_path, name, mime, retry_id)
            .await
    }
    pub async fn remove_attachment(
        &self,
        host: String,
        id: String,
        upload_id: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.remove_attachment(id, upload_id).await
    }
    pub async fn select_agent(&self, host: String, id: String) -> Result<(), AppError> {
        self.runtime(&host)?.select_agent(id).await
    }
    pub async fn prompt_agent(
        &self,
        host: String,
        id: String,
        text: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.prompt_agent(id, text).await
    }
    pub async fn interrupt_agent(&self, host: String, id: String) -> Result<(), AppError> {
        self.runtime(&host)?.interrupt_agent(id).await
    }
    pub async fn refresh_terminal_output(&self, host: String, id: String) -> Result<(), AppError> {
        self.require_selected(&host)?;
        self.runtime(&host)?.refresh_terminal_output(id).await
    }

    pub fn subscribe_terminal_output(
        &self,
        host: String,
        id: String,
    ) -> Result<WorkspaceSubscription, AppError> {
        let runtime = self.runtime(&host)?;
        Ok(WorkspaceSubscription::new(runtime.watch_terminal(&id)?))
    }

    pub async fn send_agent_key(
        &self,
        host: String,
        id: String,
        key: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.send_agent_key(id, key).await
    }
    pub async fn respond_approval(
        &self,
        host: String,
        id: String,
        request: String,
        choice: u32,
    ) -> Result<(), AppError> {
        self.runtime(&host)?
            .respond_approval(id, request, choice)
            .await
    }
    pub async fn answer_question(
        &self,
        host: String,
        id: String,
        request: String,
        answers: Vec<QuestionAnswer>,
    ) -> Result<(), AppError> {
        self.runtime(&host)?
            .answer_question(id, request, answers)
            .await
    }
    pub async fn set_agent_paused(
        &self,
        host: String,
        id: String,
        paused: bool,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.set_agent_paused(id, paused).await
    }
    pub async fn clear_failure(&self) -> Result<(), AppError> {
        self.selected()?.clear_failure().await
    }
    fn require_selected(&self, host: &str) -> Result<(), AppError> {
        if lock(&self.state).selected.as_deref() != Some(host) {
            return Err(AppError::State("workspace changed".into()));
        }
        Ok(())
    }
    pub async fn start_desktop(
        &self,
        host: String,
        sink: Arc<dyn MediaSink>,
    ) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.require_selected(&host)?;
        self.runtime(&host)?.start_desktop(sink).await
    }
    pub async fn approve_pairing(&self, host: String, pin: String) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.require_selected(&host)?;
        self.runtime(&host)?.approve_pairing(pin).await
    }
    pub async fn set_takeover(&self, host: String, enabled: bool) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        if enabled {
            self.require_selected(&host)?;
        }
        self.runtime(&host)?.set_takeover(enabled).await
    }
    pub async fn stop_desktop(&self, host: String) -> Result<(), AppError> {
        let _guard = self.operations.lock().await;
        self.runtime(&host)?.stop_desktop().await
    }
    pub async fn capture_desktop_handoff(
        &self,
        host: String,
    ) -> Result<DesktopHandoffContext, AppError> {
        self.runtime(&host)?.capture_desktop_handoff(host).await
    }
    pub async fn read_clipboard(&self, host: String) -> Result<RemoteClipboard, AppError> {
        self.selected()?.read_clipboard(host).await
    }
    pub async fn write_clipboard(
        &self,
        host: String,
        text: String,
    ) -> Result<ClipboardPlatform, AppError> {
        self.selected()?.write_clipboard(host, text).await
    }
    pub async fn synchronize_clipboard(
        &self,
        host: String,
        local: Option<String>,
    ) -> Result<Option<String>, AppError> {
        self.selected()?.synchronize_clipboard(host, local).await
    }
    pub async fn set_chat_setting(
        &self,
        host: String,
        id: String,
        setting: String,
        value: String,
    ) -> Result<(), AppError> {
        self.runtime(&host)?
            .set_chat_setting(id, setting, value)
            .await
    }
    pub async fn load_older_history(&self, context: String) -> Result<(), AppError> {
        self.selected()?.load_older_history(context).await
    }
    pub async fn retry_history(&self) -> Result<(), AppError> {
        self.selected()?.retry_history().await
    }
    pub async fn inspect_subagent(
        &self,
        host: String,
        parent: String,
        child: String,
    ) -> Result<SubagentInspection, AppError> {
        let snapshot = self.snapshot();
        let target = snapshot
            .host_connections
            .iter()
            .find(|workspace| workspace.host_id == host)
            .and_then(|workspace| workspace.sessions.iter().find(|record| record.id == parent))
            .and_then(|record| {
                record
                    .associated_tasks
                    .iter()
                    .find(|task| task.activity.id == child)
            })
            .and_then(|task| task.session.as_ref());
        if let Some(target) = target {
            return self
                .runtime(&target.host_id)?
                .inspect_associated_session(target.host_id.clone(), target.session_id.clone())
                .await;
        }
        self.runtime(&host)?
            .inspect_subagent(host, parent, child)
            .await
    }
    pub async fn antigravity_swarm(
        &self,
        host: String,
        session_id: String,
        etag: Option<String>,
        before: Option<u32>,
    ) -> Result<SwarmSnapshot, AppError> {
        self.runtime(&host)?
            .antigravity_swarm(host, session_id, etag, before)
            .await
    }
    pub async fn inspect_swarm_member(
        &self,
        host: String,
        session_id: String,
        member_name: String,
    ) -> Result<SubagentInspection, AppError> {
        self.runtime(&host)?
            .inspect_swarm_member(host, session_id, member_name)
            .await
    }
    pub async fn chat_attachment(&self, context: String, id: String) -> Result<Vec<u8>, AppError> {
        self.selected()?.chat_attachment(context, id).await
    }
    pub async fn chat_thumbnail(&self, context: String, id: String) -> Result<Vec<u8>, AppError> {
        self.selected()?.chat_thumbnail(context, id).await
    }
    pub async fn chat_image(&self, context: String, id: String) -> Result<Vec<u8>, AppError> {
        self.selected()?.chat_image(context, id).await
    }
    pub async fn refresh_host_resources(&self, host: String) -> Result<(), AppError> {
        self.runtime(&host)?.refresh_host_resources().await
    }

    pub fn subscribe_host_resources(
        &self,
        host: String,
    ) -> Result<WorkspaceSubscription, AppError> {
        let runtime = self.runtime(&host)?;
        runtime.connection()?;
        Ok(WorkspaceSubscription::new(runtime.watch_resources()))
    }

    pub fn subscribe_swarm(
        &self,
        host: String,
        session: String,
        expanded: bool,
    ) -> Result<Option<SwarmSubscription>, AppError> {
        self.runtime(&host)?.watch_swarm(session, expanded)
    }
    pub async fn refresh_skills(&self, id: String) -> Result<(), AppError> {
        self.selected()?.refresh_skills(id).await
    }
    pub async fn select_skill(
        &self,
        host: String,
        id: String,
        path: String,
        selected: bool,
    ) -> Result<(), AppError> {
        self.runtime(&host)?.select_skill(id, path, selected).await
    }
}

#[cfg(test)]
mod tests {
    use super::super::recovery_tests::Fixture;
    use super::*;

    #[test]
    fn placement_recommends_a_connected_host_with_a_fresh_sample_and_a_provider() {
        use crate::resources::{GIB, HostResources, MemoryPressure};

        let now = Instant::now();
        let ready = Snapshot {
            connection: ConnectionPhase::Connected,
            resources_observed_at: Some(now),
            host_resources: Some(HostResources {
                available: true,
                sampled_at_ms: 1,
                cpu_percent: Some(10.0),
                cpu_cores: 8,
                memory_total_bytes: 16 * GIB,
                memory_available_bytes: 8 * GIB,
                agent_memory_limit_bytes: 8 * GIB,
                limit_enforced: true,
                memory_pressure: MemoryPressure::Normal,
                can_start_agents: true,
                ..HostResources::default()
            }),
            providers: vec![providers::Provider {
                id: "codex".into(),
                managed_chat: true,
                models: false,
                attachments: false,
                skills: false,
                usage: false,
                pause: false,
                terminal: false,
                release: false,
            }],
            ..Snapshot::default()
        };
        let mut busy = ready.clone();
        busy.host_resources.as_mut().unwrap().cpu_percent = Some(80.0);
        let workspaces = BTreeMap::from([
            ("busy".into(), busy),
            (
                "a-disconnected".into(),
                Snapshot {
                    connection: ConnectionPhase::Disconnected,
                    ..ready.clone()
                },
            ),
            (
                "b-stale".into(),
                Snapshot {
                    resources_observed_at: Some(now - Duration::from_secs(16)),
                    ..ready.clone()
                },
            ),
            (
                "c-unavailable".into(),
                Snapshot {
                    providers: Vec::new(),
                    ..ready.clone()
                },
            ),
            ("d-ready".into(), ready.clone()),
            ("z-ready".into(), ready.clone()),
        ]);
        assert_eq!(
            recommended_session_host(&workspaces, now).as_deref(),
            Some("d-ready")
        );
        assert_eq!(
            recommended_session_host(&workspaces, now + Duration::from_secs(16)),
            None
        );

        // macOS hosts without cgroup hard budgets participate using host CPU/RAM telemetry.
        let mut mac_idle = ready.clone();
        if let Some(res) = mac_idle.host_resources.as_mut() {
            res.budget_supported = false;
            res.limit_enforced = false;
            res.agent_memory_limit_bytes = 0;
            res.cpu_percent = Some(5.0);
            res.memory_available_bytes = 12 * GIB;
        }
        let mut with_mac = workspaces;
        with_mac.insert("mac-mini".into(), mac_idle);
        assert_eq!(
            recommended_session_host(&with_mac, now).as_deref(),
            Some("mac-mini")
        );
    }

    #[tokio::test]
    async fn removing_saved_hosts_is_distinct_from_forgetting_trust_and_persists() {
        let fixture = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::with_auth(
            fixture.core.secrets.clone(),
            fixture.core.observer.clone(),
            AuthRegistry::loopback_for_test(),
        );
        let host = fixture.core.host("host").unwrap();
        client
            .initialize(
                directory.path().into(),
                "host-removal".into(),
                LegacyImport {
                    source: "host-removal".into(),
                    host: Some(host.clone()),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client
            .save_host(Host {
                id: "other".into(),
                host: "other.invalid".into(),
                ..host
            })
            .await
            .unwrap();
        client.select_host("host".into()).await.unwrap();
        client.forget_host("host".into()).await.unwrap();
        assert_eq!(
            client.snapshot().hosts.len(),
            2,
            "forgetting trust preserves the saved target"
        );
        let original = client.runtime("host").unwrap();
        let other = client.runtime("other").unwrap();
        other.set_connection_intent(Some("other".into())).unwrap();
        client.remove_host("host".into()).await.unwrap();
        let snapshot = client.snapshot();
        assert_eq!(snapshot.hosts.len(), 1);
        assert_eq!(snapshot.selected_host.as_deref(), Some("other"));
        assert!(Arc::ptr_eq(&other, &client.runtime("other").unwrap()));
        assert!(lock(&client.base.connection_intents).contains("other"));
        let mut late = original.snapshot();
        late.revision = u64::MAX;
        client.accept(Some("host".into()), late);
        assert!(
            client
                .snapshot()
                .host_connections
                .iter()
                .all(|workspace| workspace.host_id != "host")
        );
        drop(client);
        let reopened = ClientCore::with_auth(
            fixture.core.secrets.clone(),
            fixture.core.observer.clone(),
            AuthRegistry::loopback_for_test(),
        );
        reopened
            .initialize(
                directory.path().into(),
                "host-removal".into(),
                LegacyImport {
                    source: "host-removal".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        assert_eq!(reopened.snapshot().hosts.len(), 1);
        reopened.remove_host("other".into()).await.unwrap();
        assert!(reopened.snapshot().hosts.is_empty());
        assert!(reopened.snapshot().selected_host.is_none());
        assert!(reopened.snapshot().host_connections.is_empty());
        assert!(lock(&reopened.base.connection_intents).is_empty());
        fixture.stop().await;
    }

    async fn until(mut condition: impl FnMut() -> bool) {
        tokio::time::timeout(Duration::from_secs(12), async {
            while !condition() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("multi-host condition timed out");
    }

    #[tokio::test]
    async fn reading_history_during_initialization_keeps_workspace_ready() {
        struct StartupReader {
            client: Mutex<std::sync::Weak<ClientCore>>,
            read: AtomicBool,
        }
        impl Observer for StartupReader {
            fn changed(&self, snapshot: Snapshot) {
                // Android requests a conversation delta for every published snapshot,
                // including the saved host published before initialization completes.
                if snapshot.selected_host.is_some()
                    && !snapshot.initialized
                    && !self.read.swap(true, Ordering::SeqCst)
                {
                    let client = lock(&self.client).upgrade().unwrap();
                    client.conversation_since("", 0);
                }
            }
        }

        let fixture = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let reader = Arc::new(StartupReader {
            client: Mutex::new(std::sync::Weak::new()),
            read: AtomicBool::new(false),
        });
        let client = ClientCore::new(fixture.core.secrets.clone(), reader.clone());
        *lock(&reader.client) = Arc::downgrade(&client);
        client
            .initialize(
                directory.path().into(),
                "startup-reader".into(),
                LegacyImport {
                    source: "startup-reader".into(),
                    host: Some(fixture.core.host("host").unwrap()),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();

        assert!(reader.read.load(Ordering::SeqCst));
        let snapshot = client.snapshot();
        assert!(snapshot.initialized);
        assert!(snapshot.key.is_some());
        assert!(!snapshot.device_id.is_empty());
        assert_eq!(snapshot.selected_host.as_deref(), Some("host"));
        assert!(client.runtime("host").unwrap().snapshot().initialized);
        fixture.stop().await;
    }

    #[tokio::test]
    async fn sidebar_orders_offline_sessions_across_hosts_and_opens_the_exact_target() {
        use kite_agent::sessions::{
            Catalog, DelegationPolicy, Record, SessionDelegation, SessionParent,
        };

        let fixture = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::new(fixture.core.secrets.clone(), fixture.core.observer.clone());
        let host = fixture.core.host("host").unwrap();
        client
            .initialize(
                directory.path().into(),
                "grouped-workspaces".into(),
                LegacyImport {
                    source: "grouped".into(),
                    host: Some(host.clone()),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client
            .save_host(Host {
                id: "mini".into(),
                ..host.clone()
            })
            .await
            .unwrap();
        for (machine, created_ms) in [("host", 10), ("mini", 20)] {
            let mut records = vec![Record::draft(
                "same-session".into(),
                "codex".into(),
                format!("{machine} build"),
                None,
                created_ms,
            )];
            if machine == "host" {
                let mut task = Record::draft(
                    "disk-check".into(),
                    "antigravity".into(),
                    "Disk check".into(),
                    None,
                    30,
                );
                task.delegation = Some(SessionDelegation {
                    parent: Some(SessionParent {
                        machine: "mini".into(),
                        session_id: "same-session".into(),
                        provider: Some("codex".into()),
                    }),
                    spawned_by: None,
                    label: None,
                    role: None,
                    policy: DelegationPolicy::Strict,
                    worktree_isolated: None,
                    write_lock: None,
                    inherited_from_parent: None,
                });
                records.push(task);
            }
            let core = client.runtime(machine).unwrap();
            core.install_catalog(
                machine,
                &Catalog {
                    revision: 1,
                    now_ms: 30,
                    sessions: records,
                },
            )
            .unwrap();
            core.restore_session_cache();
        }
        let snapshot = client.snapshot();
        assert_eq!(snapshot.host_connections.len(), 2);
        assert!(
            snapshot
                .host_connections
                .iter()
                .all(|workspace| workspace.connection == ConnectionPhase::Disconnected)
        );
        let oldest_first = [
            ConversationKey::new("host", "same-session"),
            ConversationKey::new("mini", "same-session"),
            ConversationKey::new("host", "disk-check"),
        ];
        assert_eq!(
            snapshot.workspace_session_order,
            oldest_first.iter().rev().cloned().collect::<Vec<_>>()
        );
        client
            .open_workspace_session("mini".into(), "same-session".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("mini"));
        assert_eq!(client.snapshot().sessions[0].title, "mini build");
        let selected = client.snapshot();
        let task = selected.sessions[0].associated_tasks[0]
            .session
            .as_ref()
            .unwrap();
        assert_eq!((&*task.host_id, &*task.session_id), ("host", "disk-check"));
        assert!(!task.connected);
        assert!(selected.host_connections.iter().any(|workspace| {
            workspace.host_id == task.host_id
                && workspace
                    .sessions
                    .iter()
                    .any(|session| session.id == task.session_id && session.delegated_child)
        }));
        assert!(
            client
                .open_workspace_session("host".into(), "missing-session".into())
                .await
                .is_err()
        );
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("mini"));
        client
            .set_workspace_sort(SessionSort::Oldest)
            .await
            .unwrap();
        assert_eq!(client.snapshot().workspace_session_order, oldest_first);
        client
            .save_host(Host {
                id: "new-machine".into(),
                ..host
            })
            .await
            .unwrap();
        assert!(
            client
                .snapshot()
                .host_connections
                .iter()
                .all(|workspace| workspace.session_sort == SessionSort::Oldest)
        );
        drop(client);
        let reopened = ClientCore::new(fixture.core.secrets.clone(), fixture.core.observer.clone());
        reopened
            .initialize(
                directory.path().into(),
                "grouped-workspaces".into(),
                LegacyImport {
                    source: "grouped".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        assert_eq!(reopened.snapshot().host_connections.len(), 3);
        assert_eq!(
            reopened.snapshot().workspace_session_sort,
            SessionSort::Oldest
        );
        assert_eq!(reopened.snapshot().workspace_session_order, oldest_first);
        assert_eq!(reopened.snapshot().selected_host.as_deref(), Some("mini"));
        assert_eq!(
            reopened.snapshot().selected_session.as_deref(),
            Some("same-session")
        );
        assert_eq!(
            reopened
                .snapshot()
                .host_connections
                .iter()
                .filter(|workspace| !workspace.sessions.is_empty())
                .count(),
            2
        );
        fixture.stop().await;
    }

    #[tokio::test]
    async fn hosts_stay_connected_when_switching_and_recover_independently() {
        let first = Fixture::new(false).await;
        let second = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::with_auth(
            first.core.secrets.clone(),
            first.core.observer.clone(),
            AuthRegistry::loopback_for_test(),
        );
        let mut other = second.core.host("host").unwrap();
        other.id = "other".into();
        let keys = [&first, &second]
            .into_iter()
            .flat_map(|f| {
                lock(&f.core.store)
                    .as_ref()
                    .unwrap()
                    .data()
                    .trusted_keys
                    .clone()
            })
            .collect();
        client
            .initialize(
                directory.path().into(),
                "owned-multi-host".into(),
                LegacyImport {
                    source: "multi-host".into(),
                    host: Some(first.core.host("host").unwrap()),
                    trusted_keys: keys,
                },
            )
            .await
            .unwrap();
        client.save_host(other.clone()).await.unwrap();
        client.connect("host".into()).await.unwrap();
        until(|| client.snapshot().connection == ConnectionPhase::Connected).await;
        let original = client.runtime("host").unwrap().connection().unwrap();
        client.connect(other.id.clone()).await.unwrap();
        until(|| client.snapshot().connection == ConnectionPhase::Connected).await;
        let background = client.runtime("other").unwrap().connection().unwrap();
        client.select_host("host".into()).await.unwrap();
        client.connect(other.id.clone()).await.unwrap();
        assert!(Arc::ptr_eq(
            &original,
            &client.runtime("host").unwrap().connection().unwrap()
        ));
        assert!(Arc::ptr_eq(
            &background,
            &client.runtime("other").unwrap().connection().unwrap()
        ));
        assert_eq!(
            client
                .snapshot()
                .host_connections
                .iter()
                .filter(|h| h.connection == ConnectionPhase::Connected)
                .count(),
            2
        );
        // Connection readiness precedes the asynchronous catalogue. Establish a
        // real selection before verifying that passive quota reads retain it.
        let session = "a".repeat(32);
        until(|| {
            client
                .snapshot()
                .sessions
                .iter()
                .any(|row| row.id == session)
        })
        .await;
        client
            .open_session(other.id.clone(), session.clone())
            .await
            .unwrap();
        let selected = client.snapshot().selected_host;
        let quotas = client.workspace_account_usage().await.unwrap();
        assert_eq!(quotas.len(), 2);
        assert!(quotas.iter().all(|row| {
            row.status == HostAccountUsageStatus::Ready
                && row.providers[0].usage.plan.as_deref() == Some("fixture-plan")
        }));
        assert_eq!(client.snapshot().selected_host, selected);
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some(session.as_str())
        );

        // A slow third handshake must neither restart on selection nor block established hosts.
        let pending_listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let mut pending = other.clone();
        pending.id = "pending".into();
        pending.port = pending_listener.local_addr().unwrap().port();
        client.save_host(pending).await.unwrap();
        client.connect("pending".into()).await.unwrap();
        let generation = client
            .runtime("pending")
            .unwrap()
            .generation
            .load(Ordering::SeqCst);
        client.connect("pending".into()).await.unwrap();
        assert_eq!(
            client
                .runtime("pending")
                .unwrap()
                .generation
                .load(Ordering::SeqCst),
            generation
        );
        client.disconnect_host("pending".into()).await.unwrap();
        client.select_host("other".into()).await.unwrap();

        original.ssh.close().await.unwrap();
        client.runtime("host").unwrap().network_changed(true);
        until(|| {
            client
                .runtime("host")
                .unwrap()
                .connection()
                .is_ok_and(|c| !Arc::ptr_eq(&original, &c))
                && client.runtime("host").unwrap().snapshot().connection
                    == ConnectionPhase::Connected
        })
        .await;
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("other"));
        assert!(Arc::ptr_eq(
            &background,
            &client.runtime("other").unwrap().connection().unwrap()
        ));

        client.disconnect_host("host".into()).await.unwrap();
        assert_eq!(
            client.runtime("other").unwrap().snapshot().connection,
            ConnectionPhase::Connected
        );
        let persisted: recovery::Connections = lock(&client.base.store)
            .as_ref()
            .unwrap()
            .read_document("connections")
            .unwrap()
            .unwrap();
        assert_eq!(persisted.hosts, BTreeSet::from(["other".into()]));

        // Clean shutdown flushes transports without erasing persisted intents,
        // so reopening the client restores every previously connected host.
        client.select_host("host".into()).await.unwrap();
        client.shutdown().await.unwrap();
        let after_shutdown: recovery::Connections = lock(&client.base.store)
            .as_ref()
            .unwrap()
            .read_document("connections")
            .unwrap()
            .unwrap();
        assert_eq!(after_shutdown.hosts, BTreeSet::from(["other".into()]));
        drop(client);
        let reopened = ClientCore::with_auth(
            first.core.secrets.clone(),
            first.core.observer.clone(),
            AuthRegistry::loopback_for_test(),
        );
        reopened
            .initialize(
                directory.path().into(),
                "owned-multi-host".into(),
                LegacyImport {
                    source: "multi-host".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        reopened.restore_connection().await.unwrap();
        until(|| {
            reopened.runtime("other").unwrap().snapshot().connection == ConnectionPhase::Connected
        })
        .await;
        assert_eq!(reopened.snapshot().selected_host.as_deref(), Some("host"));
        assert_eq!(
            reopened.snapshot().connection,
            ConnectionPhase::Disconnected
        );
        reopened.disconnect_all().await.unwrap();
        assert!(lock(&reopened.base.connection_intents).is_empty());
        first.stop().await;
        second.stop().await;
    }

    #[tokio::test]
    async fn workspace_selection_sort_and_bound_actions_do_not_leak_between_hosts() {
        let first = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::new(first.core.secrets.clone(), first.core.observer.clone());
        let host = first.core.host("host").unwrap();
        client
            .initialize(
                directory.path().into(),
                "owned-multi-host".into(),
                LegacyImport {
                    source: "multi-host".into(),
                    host: Some(host.clone()),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client
            .save_host(Host {
                id: "other".into(),
                ..host
            })
            .await
            .unwrap();
        let records: Vec<_> = ["first", "second"]
            .into_iter()
            .enumerate()
            .map(|(i, id)| {
                kite_agent::sessions::Record::draft(
                    id.into(),
                    "codex".into(),
                    id.into(),
                    None,
                    i as i64,
                )
            })
            .collect();
        for host in ["host", "other"] {
            let runtime = client.runtime(host).unwrap();
            runtime
                .install_catalog(
                    host,
                    &kite_agent::sessions::Catalog {
                        revision: 1,
                        now_ms: 1,
                        sessions: records.clone(),
                    },
                )
                .unwrap();
            runtime.restore_session_cache();
        }
        client
            .open_session("host".into(), "first".into())
            .await
            .unwrap();
        client
            .set_session_sort("host".into(), SessionSort::Oldest)
            .await
            .unwrap();
        client.select_host("other".into()).await.unwrap();
        client
            .open_session("other".into(), "second".into())
            .await
            .unwrap();
        // An action captured before switching keeps the original host, including identical IDs.
        client
            .open_session("host".into(), "first".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("other"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("second")
        );
        assert_eq!(client.snapshot().session_sort, SessionSort::Newest);
        client.select_host("host".into()).await.unwrap();
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("first"));
        assert_eq!(client.snapshot().session_sort, SessionSort::Oldest);
        assert_eq!(client.snapshot().sessions[0].id, "first");
        assert!(
            client
                .open_session("missing-host".into(), "first".into())
                .await
                .is_err()
        );
        drop(client);
        let restored = ClientCore::new(first.core.secrets.clone(), first.core.observer.clone());
        restored
            .initialize(
                directory.path().into(),
                "owned-multi-host".into(),
                LegacyImport {
                    source: "multi-host".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        assert_eq!(
            restored.snapshot().selected_session.as_deref(),
            Some("first")
        );
        assert_eq!(restored.snapshot().session_sort, SessionSort::Oldest);
        restored.select_host("other".into()).await.unwrap();
        assert_eq!(
            restored.snapshot().selected_session.as_deref(),
            Some("second")
        );
        assert_eq!(restored.snapshot().session_sort, SessionSort::Newest);
        first.stop().await;
    }

    #[tokio::test]
    async fn multi_host_unified_inbox_aggregates_pending_actions_badges_and_clears_immediately() {
        let first = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::new(first.core.secrets.clone(), first.core.observer.clone());
        let mut host_a = first.core.host("host").unwrap();
        host_a.id = "host-a".into();
        host_a.host = "alpha.ts.net".into();
        let mut host_b = host_a.clone();
        host_b.id = "host-b".into();
        host_b.host = "beta.ts.net".into();
        client
            .initialize(
                directory.path().into(),
                "unified-inbox".into(),
                LegacyImport {
                    source: "unified-inbox".into(),
                    host: Some(host_a),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client.save_host(host_b).await.unwrap();

        let runtime_a = client.runtime("host-a").unwrap();
        let runtime_b = client.runtime("host-b").unwrap();

        // Populate connected workspaces with live pending actions:
        // host-a has a pending Approval; host-b has a pending Question.
        runtime_a.update_state(|state| {
            state.snapshot.connection = ConnectionPhase::Connected;
            state.snapshot.machine = Some("wen-h255".into());
            state.snapshot.sessions = vec![ConversationSession {
                id: "sess-a".into(),
                provider: "codex".into(),
                title: "Build release".into(),
                preview: String::new(),
                cwd: None,
                archived: false,
                updated_ms: 100,
                created_ms: 100,
                agent_id: Some("t1".into()),
                status: "blocked".into(),
                recorded: true,
                subagents: Vec::new(),
                associated_tasks: Vec::new(),
                subagents_error: false,
                delegation: None,
                delegated_child: false,
                git_workspace: None,
                handoff: None,
                workflow_summary: None,
                unread_count: 0,
            }];
            state.pending_details.insert(
                "sess-a".into(),
                live::PendingActionDetail {
                    kind: InboxPendingActionKind::Approval,
                    summary: "cargo test --release".into(),
                    key: "a1".into(),
                    observed_ms: 150,
                },
            );
        });
        runtime_b.update_state(|state| {
            state.snapshot.connection = ConnectionPhase::Connected;
            state.snapshot.sessions = vec![ConversationSession {
                id: "sess-b".into(),
                provider: "antigravity".into(),
                title: "Confirm deploy".into(),
                preview: String::new(),
                cwd: None,
                archived: false,
                updated_ms: 200,
                created_ms: 200,
                agent_id: Some("t2".into()),
                status: "question".into(),
                recorded: true,
                subagents: Vec::new(),
                associated_tasks: Vec::new(),
                subagents_error: false,
                delegation: None,
                delegated_child: false,
                git_workspace: None,
                handoff: None,
                workflow_summary: None,
                unread_count: 0,
            }];
            state.pending_details.insert(
                "sess-b".into(),
                live::PendingActionDetail {
                    kind: InboxPendingActionKind::Question,
                    summary: "Ship to staging now?".into(),
                    key: "q1".into(),
                    observed_ms: 250,
                },
            );
        });

        let snapshot = client.snapshot();
        assert_eq!(snapshot.pending_action_count, 2);
        assert_eq!(snapshot.pending_actions.len(), 2);
        // Sorted newest updated_ms first (sess-b 250 > sess-a 150).
        assert_eq!(snapshot.pending_actions[0].host_id, "host-b");
        assert_eq!(snapshot.pending_actions[0].host_label, "beta.ts.net");
        assert_eq!(snapshot.pending_actions[0].session_id, "sess-b");
        assert_eq!(snapshot.pending_actions[0].provider, "antigravity");
        assert_eq!(
            snapshot.pending_actions[0].kind,
            InboxPendingActionKind::Question
        );
        assert_eq!(snapshot.pending_actions[0].summary, "Ship to staging now?");
        assert_eq!(snapshot.pending_actions[1].host_id, "host-a");
        assert_eq!(snapshot.pending_actions[1].host_label, "wen-h255");
        assert_eq!(snapshot.pending_actions[1].session_id, "sess-a");
        assert_eq!(
            snapshot.pending_actions[1].kind,
            InboxPendingActionKind::Approval
        );
        assert_eq!(snapshot.pending_actions[1].summary, "cargo test --release");

        // Resolving host-a's pending action clears it immediately from ClientCore snapshot.
        runtime_a.update_state(|state| {
            state.pending_details.remove("sess-a");
            state.snapshot.sessions[0].status = "working".into();
        });
        let after_resolve = client.snapshot();
        assert_eq!(after_resolve.pending_action_count, 1);
        assert_eq!(after_resolve.pending_actions[0].session_id, "sess-b");

        // Disconnecting host-b clears its live pending action immediately.
        runtime_b.update_state(|state| {
            state.snapshot.connection = ConnectionPhase::Reconnecting;
        });
        assert_eq!(client.snapshot().pending_action_count, 0);
        assert!(client.snapshot().pending_actions.is_empty());

        // Durable notifications across hosts + unread_count + mark_session / mark_all read.
        // Install host catalogs first so sess-a (host-a) and sess-b (host-b) are in L (B-9).
        runtime_a
            .install_catalog(
                "host-a",
                &kite_agent::sessions::Catalog {
                    now_ms: 1,
                    revision: 1,
                    sessions: vec![kite_agent::sessions::Record::draft(
                        "sess-a".into(),
                        "codex".into(),
                        "Build release".into(),
                        None,
                        1,
                    )],
                },
            )
            .unwrap();
        runtime_b
            .install_catalog(
                "host-b",
                &kite_agent::sessions::Catalog {
                    now_ms: 1,
                    revision: 1,
                    sessions: vec![kite_agent::sessions::Record::draft(
                        "sess-b".into(),
                        "antigravity".into(),
                        "Confirm deploy".into(),
                        None,
                        1,
                    )],
                },
            )
            .unwrap();
        let id_a = format!("host-a/{}", "1".repeat(64));
        let id_b = format!("host-b/{}", "2".repeat(64));
        let n1 = client
            .receive_push(
                id_a.clone(),
                crate::AgentNoticeKind::Attention,
                "sess-a".into(),
                1000,
            )
            .await
            .unwrap();
        assert_eq!(n1.host_label, "wen-h255");
        let n2 = client
            .receive_push_payload(
                serde_json::json!({
                    "version": 1,
                    "kite_notice_id": id_b,
                    "kind": "question",
                    "host_id": "host-b",
                    "session_id": "sess-b",
                    "created_ms": 2000,
                    "session_title": "Confirm deploy"
                })
                .to_string(),
            )
            .await
            .unwrap();
        assert_eq!(n2.host_label, "beta.ts.net");
        assert_eq!(n2.title, "Confirm deploy");
        assert_eq!(client.snapshot().unread_total, 2);

        let all = client.notifications();
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].host_label, "beta.ts.net");
        assert_eq!(all[1].host_label, "wen-h255");

        // A stale host can deliver a push before a child appears in its catalog.
        // Push before catalog is excluded from unread_total by U1; learning the lineage
        // prunes the child notice on this host only while keeping sess-a intact.
        client
            .receive_push(
                format!("host-a/{}", "3".repeat(64)),
                crate::AgentNoticeKind::Question,
                "sess-b".into(),
                3000,
            )
            .await
            .unwrap();
        assert_eq!(client.snapshot().unread_total, 2);
        let parent_a = kite_agent::sessions::Record::draft(
            "sess-a".into(),
            "codex".into(),
            "Build release".into(),
            None,
            1,
        );
        let mut child = kite_agent::sessions::Record::draft(
            "sess-b".into(),
            "ply".into(),
            "Child".into(),
            None,
            1,
        );
        child.delegation = Some(
            serde_json::from_value(serde_json::json!({
                "parent":{"machine":"host-b","sessionId":"sess-b"}, "policy":"auto"
            }))
            .unwrap(),
        );
        runtime_a
            .install_catalog(
                "host-a",
                &kite_agent::sessions::Catalog {
                    now_ms: 2,
                    revision: 2,
                    sessions: vec![parent_a, child],
                },
            )
            .unwrap();
        assert_eq!(client.snapshot().unread_total, 2);
        assert_eq!(client.notifications()[0].host_id, "host-b");
        // Known delegated-child pushes are rejected before inserting or persisting (B-10).
        let child_push_1_id = format!("host-a/{}", "4".repeat(64));
        assert!(
            client
                .receive_push(
                    child_push_1_id.clone(),
                    crate::AgentNoticeKind::Completed,
                    "sess-b".into(),
                    4000,
                )
                .await
                .is_err()
        );
        let child_push_2_id = format!("host-a/{}", "6".repeat(64));
        assert!(
            client
                .receive_push(
                    child_push_2_id.clone(),
                    crate::AgentNoticeKind::Attention,
                    "sess-b".into(),
                    4001,
                )
                .await
                .is_err()
        );
        assert_eq!(client.snapshot().unread_total, 2);
        assert!(
            client
                .notifications()
                .iter()
                .all(|n| n.id != child_push_1_id && n.id != child_push_2_id)
        );
        let persisted_notices = lock(&client.base.store)
            .as_ref()
            .unwrap()
            .read_document::<serde_json::Value>("notifications")
            .unwrap()
            .unwrap_or_default();
        let persisted_str = persisted_notices.to_string();
        assert!(!persisted_str.contains(&child_push_1_id));
        assert!(!persisted_str.contains(&child_push_2_id));

        // Add listable session `other` on host-b so its push enters L.
        runtime_b
            .install_catalog(
                "host-b",
                &kite_agent::sessions::Catalog {
                    now_ms: 2,
                    revision: 2,
                    sessions: vec![
                        kite_agent::sessions::Record::draft(
                            "sess-b".into(),
                            "antigravity".into(),
                            "Confirm deploy".into(),
                            None,
                            1,
                        ),
                        kite_agent::sessions::Record::draft(
                            "other".into(),
                            "antigravity".into(),
                            "Other".into(),
                            None,
                            2,
                        ),
                    ],
                },
            )
            .unwrap();
        runtime_b.update_state(|state| {
            state.snapshot.sessions.push(ConversationSession {
                id: "other".into(),
                provider: "antigravity".into(),
                title: "Other".into(),
                preview: String::new(),
                cwd: None,
                archived: false,
                updated_ms: 210,
                created_ms: 210,
                agent_id: None,
                status: "saved".into(),
                recorded: true,
                subagents: Vec::new(),
                associated_tasks: Vec::new(),
                subagents_error: false,
                delegation: None,
                delegated_child: false,
                git_workspace: None,
                handoff: None,
                workflow_summary: None,
                unread_count: 0,
            });
        });
        // One plan can alert many notices but only mark the ones being viewed read.
        let incoming = format!("host-b/{}", "5".repeat(64));
        client
            .receive_push(
                incoming.clone(),
                crate::AgentNoticeKind::Question,
                "other".into(),
                5000,
            )
            .await
            .unwrap();
        let revision = client.snapshot().notification_revision;
        for _ in 0..2 {
            client
                .acknowledge_notifications(vec![id_a.clone()], vec![id_b.clone(), "evicted".into()])
                .await
                .unwrap();
            assert_eq!(client.snapshot().notification_revision, revision + 1);
            assert_eq!(client.snapshot().unread_total, 2);
            assert!(
                client
                    .notifications()
                    .iter()
                    .all(|item| item.alerted == (item.id != incoming))
            );
        }
        client
            .mark_session_notifications_read("host-b".into(), "other".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().unread_total, 1);

        client.mark_all_notifications_read().await.unwrap();
        assert_eq!(client.snapshot().unread_total, 0);
        assert!(client.notifications().iter().all(|n| n.read && n.alerted));

        first.stop().await;
    }

    #[test]
    fn mixed_multi_host_privacy_mode_folds_conservatively_to_generic() {
        assert_eq!(
            fold_privacy_mode(Some(PushPrivacyMode::Labels), PushPrivacyMode::Generic),
            PushPrivacyMode::Generic
        );
        assert_eq!(
            fold_privacy_mode(Some(PushPrivacyMode::Generic), PushPrivacyMode::Labels),
            PushPrivacyMode::Generic
        );
        assert_eq!(
            fold_privacy_mode(Some(PushPrivacyMode::Labels), PushPrivacyMode::Labels),
            PushPrivacyMode::Labels
        );
        assert_eq!(
            fold_privacy_mode(None, PushPrivacyMode::Labels),
            PushPrivacyMode::Labels
        );
    }

    #[tokio::test]
    async fn control_room_refreshes_caches_claude_and_labels_and_runs_worktrees() {
        let first = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::with_auth(
            first.core.secrets.clone(),
            first.core.observer.clone(),
            AuthRegistry::loopback_for_test(),
        );
        let online_host = first.core.host("host").unwrap();
        let mut offline_host = online_host.clone();
        offline_host.id = "offline-box".into();
        offline_host.host = "offline.ts.net".into();
        let keys = lock(&first.core.store)
            .as_ref()
            .unwrap()
            .data()
            .trusted_keys
            .clone()
            .into_iter()
            .collect();
        client
            .initialize(
                directory.path().into(),
                "control-room".into(),
                LegacyImport {
                    source: "control-room".into(),
                    host: Some(online_host),
                    trusted_keys: keys,
                },
            )
            .await
            .unwrap();
        client.save_host(offline_host).await.unwrap();
        client.connect("host".into()).await.unwrap();
        until(|| client.snapshot().connection == ConnectionPhase::Connected).await;

        let summary = client.refresh_control_room().await.unwrap();
        assert_eq!(summary.total_hosts, 2);
        assert_eq!(summary.connected_hosts, 1);

        let online_card = summary.hosts.iter().find(|h| h.host_id == "host").unwrap();
        assert_eq!(online_card.terminal_backend, TerminalBackendKind::HerdrCore);
        assert_eq!(
            online_card.account_usage_status,
            HostAccountUsageStatus::Ready
        );
        assert_eq!(online_card.providers_usage.len(), 2);
        assert_eq!(online_card.providers_usage[0].provider, "codex");
        assert_eq!(
            online_card.providers_usage[0].account_label.as_deref(),
            Some("Work Pro")
        );
        assert_eq!(online_card.providers_usage[1].provider, "claude");
        assert_eq!(
            online_card.providers_usage[1].account_label.as_deref(),
            Some("Personal Max")
        );
        assert_eq!(
            online_card.providers_usage[1].usage.plan.as_deref(),
            Some("max")
        );
        assert!(online_card.usage_updated_ms.is_some());

        let offline_card = summary
            .hosts
            .iter()
            .find(|h| h.host_id == "offline-box")
            .unwrap();
        assert_eq!(offline_card.connection, ConnectionPhase::Disconnected);
        assert_eq!(
            offline_card.account_usage_status,
            HostAccountUsageStatus::Offline
        );
        assert!(offline_card.placement_score.is_none());

        // ClientCore worktree delegation works end-to-end.
        let wt = client.list_worktrees("host".into()).await.unwrap();
        assert_eq!(wt.repos.len(), 1);
        let created = client
            .create_worktree(
                "host".into(),
                CreateWorktreeRequest {
                    repo_root: "/home/fixture/workspace/Kite".into(),
                    branch: "feat/client-wt".into(),
                    base_ref: None,
                    path: None,
                    create_branch: true,
                },
            )
            .await
            .unwrap();
        assert_eq!(created.branch, "feat/client-wt");
        client
            .remove_worktree("host".into(), created.path, true)
            .await
            .unwrap();

        // Disconnecting preserves last-known usage as stale + Offline in Control Room.
        client.disconnect_host("host".into()).await.unwrap();
        let after_disconnect = client.snapshot().control_room;
        assert_eq!(after_disconnect.connected_hosts, 0);
        let host_after = after_disconnect
            .hosts
            .iter()
            .find(|h| h.host_id == "host")
            .unwrap();
        assert_eq!(
            host_after.account_usage_status,
            HostAccountUsageStatus::Offline
        );
        assert_eq!(host_after.providers_usage.len(), 2);
        assert!(host_after.providers_usage.iter().all(|row| row.usage.stale));

        first.stop().await;
    }

    #[tokio::test]
    async fn control_room_aggregates_sessions_telemetry_placement_and_unread_across_hosts() {
        use crate::resources::{GIB, HostResources, MemoryPressure};

        let first = Fixture::new(false).await;
        let directory = tempfile::tempdir().unwrap();
        let client = ClientCore::new(first.core.secrets.clone(), first.core.observer.clone());
        let mut host_a = first.core.host("host").unwrap();
        host_a.id = "host-a".into();
        host_a.host = "alpha.ts.net".into();
        let mut host_b = host_a.clone();
        host_b.id = "host-b".into();
        host_b.host = "beta.ts.net".into();
        client
            .initialize(
                directory.path().into(),
                "control-room-agg".into(),
                LegacyImport {
                    source: "control-room-agg".into(),
                    host: Some(host_a),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client.save_host(host_b).await.unwrap();

        let rt_a = client.runtime("host-a").unwrap();
        rt_a.update_state(|state| {
            state.snapshot.connection = ConnectionPhase::Connected;
            state.snapshot.terminal_backend = TerminalBackendKind::None;
            state.snapshot.machine = Some("wen-h255".into());
            state.snapshot.resources_observed_at = Some(Instant::now());
            state.snapshot.host_resources = Some(HostResources {
                available: true,
                sampled_at_ms: 42,
                cpu_percent: Some(20.0),
                cpu_cores: 8,
                memory_total_bytes: 32 * GIB,
                memory_available_bytes: 24 * GIB,
                agent_memory_used_bytes: 2 * GIB,
                agent_memory_limit_bytes: 16 * GIB,
                limit_enforced: true,
                memory_pressure: MemoryPressure::Normal,
                can_start_agents: true,
                cpu_temp_c: Some(54.5),
                package_power_watts: Some(18.0),
                ..HostResources::default()
            });
            state.snapshot.providers = vec![providers::Provider {
                id: "antigravity".into(),
                managed_chat: true,
                models: true,
                attachments: true,
                skills: false,
                usage: true,
                pause: false,
                terminal: false,
                release: true,
            }];
            state.snapshot.sessions = vec![
                ConversationSession {
                    id: "s-working".into(),
                    provider: "antigravity".into(),
                    title: "Working".into(),
                    preview: String::new(),
                    cwd: None,
                    archived: false,
                    updated_ms: 100,
                    created_ms: 100,
                    agent_id: Some("kite-harness-1".into()),
                    status: "working".into(),
                    recorded: true,
                    subagents: Vec::new(),
                    associated_tasks: Vec::new(),
                    subagents_error: false,
                    delegation: None,
                    delegated_child: false,
                    git_workspace: None,
                    handoff: None,
                    workflow_summary: None,
                    unread_count: 0,
                },
                ConversationSession {
                    id: "s-blocked".into(),
                    provider: "antigravity".into(),
                    title: "Blocked".into(),
                    preview: String::new(),
                    cwd: None,
                    archived: false,
                    updated_ms: 200,
                    created_ms: 200,
                    agent_id: Some("kite-harness-2".into()),
                    status: "question".into(),
                    recorded: true,
                    subagents: Vec::new(),
                    associated_tasks: Vec::new(),
                    subagents_error: false,
                    delegation: None,
                    delegated_child: false,
                    git_workspace: None,
                    handoff: None,
                    workflow_summary: None,
                    unread_count: 0,
                },
            ];
        });

        rt_a.install_catalog(
            "host-a",
            &kite_agent::sessions::Catalog {
                now_ms: 1,
                revision: 1,
                sessions: vec![
                    kite_agent::sessions::Record::draft(
                        "s-working".into(),
                        "antigravity".into(),
                        "Working".into(),
                        None,
                        100,
                    ),
                    kite_agent::sessions::Record::draft(
                        "s-blocked".into(),
                        "antigravity".into(),
                        "Blocked".into(),
                        None,
                        200,
                    ),
                ],
            },
        )
        .unwrap();
        let id_a = format!("host-a/{}", "3".repeat(64));
        client
            .receive_push(
                id_a,
                crate::AgentNoticeKind::Question,
                "s-blocked".into(),
                500,
            )
            .await
            .unwrap();

        let summary = client.snapshot().control_room;
        assert_eq!(summary.total_hosts, 2);
        assert_eq!(summary.connected_hosts, 1);
        assert_eq!(summary.working_sessions, 1);
        assert_eq!(summary.blocked_sessions, 1);
        assert_eq!(summary.pending_action_count, 1);
        assert_eq!(summary.unread_count, 1);
        assert_eq!(summary.recommended_host_id.as_deref(), Some("host-a"));

        let card_a = summary
            .hosts
            .iter()
            .find(|h| h.host_id == "host-a")
            .unwrap();
        assert_eq!(card_a.host_label, "wen-h255");
        assert_eq!(card_a.terminal_backend, TerminalBackendKind::None);
        assert_eq!(card_a.active_sessions, 2);
        assert_eq!(card_a.working_sessions, 1);
        assert_eq!(card_a.blocked_sessions, 1);
        assert_eq!(card_a.pending_action_count, 1);
        assert_eq!(card_a.unread_count, 1);
        assert!(card_a.placement_score.is_some());
        assert_eq!(
            card_a.telemetry.as_ref().and_then(|t| t.cpu_temp_c),
            Some(54.5)
        );
        assert_eq!(
            card_a
                .telemetry
                .as_ref()
                .and_then(|t| t.package_power_watts),
            Some(18.0)
        );

        let card_b = summary
            .hosts
            .iter()
            .find(|h| h.host_id == "host-b")
            .unwrap();
        assert_eq!(card_b.connection, ConnectionPhase::Disconnected);
        assert_eq!(card_b.active_sessions, 0);
        assert!(card_b.telemetry.is_none());
        assert!(card_b.placement_score.is_none());

        first.stop().await;
    }

    #[test]
    fn transient_account_usage_failure_preserves_cached_providers_as_stale_and_skips_removed_hosts()
    {
        let mut cache = BTreeMap::new();
        let saved = BTreeSet::from(["h1".to_owned(), "h2".to_owned()]);
        let ready = HostAccountUsage {
            host_id: "h1".into(),
            host: "h1.ts.net".into(),
            status: HostAccountUsageStatus::Ready,
            providers: vec![AccountUsageRow {
                provider: "codex".into(),
                account_label: Some("Work Pro".into()),
                usage: crate::AccountUsage {
                    status: crate::UsageStatus::Ready,
                    plan: Some("pro".into()),
                    stale: false,
                    ..Default::default()
                },
            }],
        };
        merge_cached_account_usage(&mut cache, &saved, std::slice::from_ref(&ready), 1_000);
        assert_eq!(cache["h1"].usage.status, HostAccountUsageStatus::Ready);
        assert_eq!(cache["h1"].updated_ms, 1_000);
        assert!(!cache["h1"].usage.providers[0].usage.stale);

        // Transient refresh failure on a connected host preserves last-known providers marked stale.
        let transient_fail = HostAccountUsage {
            host_id: "h1".into(),
            host: "h1.ts.net".into(),
            status: HostAccountUsageStatus::Unavailable,
            providers: Vec::new(),
        };
        let removed_in_flight = HostAccountUsage {
            host_id: "deleted-host".into(),
            host: "deleted.ts.net".into(),
            status: HostAccountUsageStatus::Ready,
            providers: ready.providers.clone(),
        };
        merge_cached_account_usage(
            &mut cache,
            &saved,
            &[transient_fail, removed_in_flight],
            2_000,
        );
        assert!(!cache.contains_key("deleted-host"));
        assert_eq!(
            cache["h1"].usage.status,
            HostAccountUsageStatus::Unavailable
        );
        assert_eq!(cache["h1"].updated_ms, 1_000);
        assert_eq!(cache["h1"].usage.providers.len(), 1);
        assert!(cache["h1"].usage.providers[0].usage.stale);
        assert_eq!(
            cache["h1"].usage.providers[0].account_label.as_deref(),
            Some("Work Pro")
        );

        // Subsequent Ready refresh clears staleness and updates timestamp.
        merge_cached_account_usage(&mut cache, &saved, &[ready], 3_000);
        assert_eq!(cache["h1"].usage.status, HostAccountUsageStatus::Ready);
        assert_eq!(cache["h1"].updated_ms, 3_000);
        assert!(!cache["h1"].usage.providers[0].usage.stale);
    }

    struct TestSecrets;
    impl SecretStorage for TestSecrets {
        fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(None)
        }
        fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
            Ok(())
        }
    }
    struct TestSilent;
    impl Observer for TestSilent {
        fn changed(&self, _: Snapshot) {}
    }

    async fn open_offline_client(dir: &tempfile::TempDir) -> Arc<ClientCore> {
        let client = ClientCore::new(Arc::new(TestSecrets), Arc::new(TestSilent));
        client
            .initialize(
                dir.path().to_path_buf(),
                "local".into(),
                LegacyImport {
                    source: "local".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client
    }

    #[tokio::test]
    async fn standalone_picker_is_populated_on_first_run_without_setting_any_overrides() {
        let dir = tempfile::tempdir().unwrap();
        let client = open_offline_client(&dir).await;
        let info = client.standalone_settings(None).await.unwrap();
        for p in &info.providers {
            if let Some(model) = &p.model {
                let row = p.models.iter().find(|m| &m.model == model).unwrap();
                assert!(
                    row.supported_reasoning_efforts
                        .iter()
                        .any(|e| Some(&e.reasoning_effort) == p.effort.as_ref())
                );
            }
        }
        let agy = info
            .providers
            .iter()
            .find(|p| p.provider == "antigravity")
            .unwrap();
        assert_eq!(agy.model.as_deref(), Some("gemini-4-neon"));
        let carbon = agy
            .models
            .iter()
            .find(|m| m.model == "gemini-4-carbon")
            .unwrap();
        assert_eq!(carbon.display_name, "Gemini Carbon");
        assert_eq!(
            carbon
                .supported_reasoning_efforts
                .iter()
                .map(|e| e.reasoning_effort.as_str())
                .collect::<Vec<_>>(),
            ["low", "medium", "high"]
        );
        assert!(lock(&client.runtimes).is_empty());
        assert!(client.base.standalone_params().unwrap().is_none());
    }

    #[tokio::test]
    async fn standalone_local_catalog_survives_reopen_and_live_models_supersede_it() {
        let dir = tempfile::tempdir().unwrap();
        let client = open_offline_client(&dir).await;
        let mut models = client
            .standalone_settings(None)
            .await
            .unwrap()
            .providers
            .into_iter()
            .find(|p| p.provider == "antigravity")
            .unwrap()
            .models;
        let mut custom = models.remove(0);
        custom.model = "server-only".into();
        custom.display_name = "Server".into();
        custom.default_reasoning_effort = "low".into();
        let mut hidden = custom.clone();
        hidden.model = "hidden".into();
        hidden.hidden = true;
        let flush = client
            .base
            .stage_model_catalog("antigravity", &[custom.clone(), hidden, custom])
            .unwrap();
        tokio::task::spawn_blocking(flush).await.unwrap();
        drop(client);
        let next = open_offline_client(&dir).await;
        let settings = next.standalone_settings(None).await.unwrap();
        let cached = settings
            .providers
            .iter()
            .find(|p| p.provider == "antigravity")
            .unwrap();
        assert_eq!(cached.models.len(), 1);
        assert_eq!(cached.models[0].model, "server-only");
        assert!(cached.models[0].default_reasoning_effort.is_empty());
        assert!(cached.model.is_none() && cached.effort.is_none());
        assert!(next.base.standalone_params().unwrap().is_none());

        models[0].default_reasoning_effort = "low".into();
        let mut live = StandaloneSettings::local(StandaloneDefaults::default());
        live.providers
            .iter_mut()
            .find(|p| p.provider == "antigravity")
            .unwrap()
            .add_models(models.into_iter().take(1));
        live.finish_catalog(&next.base);
        let visible = live
            .providers
            .iter()
            .find(|p| p.provider == "antigravity")
            .unwrap();
        assert_eq!(visible.models.len(), 1);
        assert_eq!(visible.models[0].model, "gemini-4-carbon");
        assert!(visible.models[0].default_reasoning_effort.is_empty());

        let other_dir = tempfile::tempdir().unwrap();
        let other = open_offline_client(&other_dir).await;
        assert!(
            other
                .standalone_settings(None)
                .await
                .unwrap()
                .providers
                .iter()
                .flat_map(|p| &p.models)
                .all(|m| m.model != "server-only")
        );
    }

    fn codex_models(settings: StandaloneSettings) -> Vec<composer::Model> {
        settings
            .providers
            .into_iter()
            .find(|p| p.provider == "codex")
            .unwrap()
            .models
    }

    #[tokio::test]
    async fn standalone_waits_for_busy_live_catalog_before_using_offline_choices() {
        let dir = tempfile::tempdir().unwrap();
        let client = open_offline_client(&dir).await;
        let mut old = codex_models(client.standalone_settings(None).await.unwrap()).remove(0);
        old.model = "other-host".into();
        let flush = client.base.stage_model_catalog("codex", &[old]).unwrap();
        flush();

        let live = super::super::approval_tests::Fixture::start("codex").await;
        lock(&client.runtimes).insert("owned-host".into(), live.core.clone());
        let guard = live.core.chat_clients.lock().await;
        let read = client.standalone_settings(None);
        tokio::pin!(read);
        tokio::select! {
            biased;
            _ = &mut read => panic!("busy live catalog was skipped"),
            _ = std::future::ready(()) => {}
        }
        drop(guard);
        let models = codex_models(read.await.unwrap());
        assert!(models.iter().any(|m| m.model == "fixture"));
        assert!(!models.iter().any(|m| m.model == "other-host"));
        live.stop().await;
    }

    #[tokio::test]
    async fn standalone_reverse_flush_across_workspaces_keeps_latest_catalog_after_restart() {
        let dir = tempfile::tempdir().unwrap();
        {
            let client = open_offline_client(&dir).await;
            let a = AppCore::workspace(&client.base, "a".into(), Arc::new(TestSilent));
            let b = AppCore::workspace(&client.base, "b".into(), Arc::new(TestSilent));
            let mut model = codex_models(client.standalone_settings(None).await.unwrap()).remove(0);
            model.model = "first-host".into();
            let first = a
                .stage_model_catalog("codex", std::slice::from_ref(&model))
                .unwrap();
            model.model = "latest-host".into();
            let latest = b.stage_model_catalog("codex", &[model]).unwrap();
            let staged = codex_models(client.standalone_settings(None).await.unwrap());
            assert_eq!(staged.len(), 1);
            assert_eq!(staged[0].model, "latest-host");
            // Deliberately complete the first installation's job last.
            latest();
            first();
        }
        let reopened = open_offline_client(&dir).await;
        let models = codex_models(reopened.standalone_settings(None).await.unwrap());
        assert_eq!(models.len(), 1);
        assert_eq!(models[0].model, "latest-host");
    }

    #[tokio::test]
    async fn standalone_preferences_work_offline_persist_and_stay_on_one_client() {
        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        let client = open_offline_client(&first).await;
        let blank = client.standalone_settings(None).await.unwrap();
        assert_eq!(blank.default_provider, "antigravity");
        assert!(
            blank
                .providers
                .iter()
                .any(|p| p.provider == "codex" && p.model.is_some())
        );
        assert!(client.base.standalone_params().unwrap().is_none());
        let update = StandaloneDefaults {
            provider: Some("codex".into()),
            model: Some("custom".into()),
            effort: None,
            policy: Some("strict".into()),
        };
        client
            .standalone_settings(Some(update.clone()))
            .await
            .unwrap();
        assert!(lock(&client.runtimes).is_empty());
        drop(client);
        let reopened = open_offline_client(&first).await;
        assert_eq!(
            reopened.standalone_settings(None).await.unwrap().defaults,
            update
        );
        assert_eq!(
            reopened.base.standalone_params().unwrap(),
            Some(serde_json::json!({"provider":"codex","model":"custom","policy":"strict"}))
        );
        assert!(
            open_offline_client(&second)
                .await
                .base
                .standalone_params()
                .unwrap()
                .is_none()
        );
        reopened
            .standalone_settings(Some(StandaloneDefaults::default()))
            .await
            .unwrap();
        assert!(reopened.base.standalone_params().unwrap().is_none());
    }

    #[tokio::test]
    async fn unread_ssot_property_test_across_random_lifecycle_sequences() {
        let dir = tempfile::tempdir().unwrap();
        let client = ClientCore::new(Arc::new(TestSecrets), Arc::new(TestSilent));
        client
            .initialize(
                dir.path().to_path_buf(),
                "prop-device".into(),
                LegacyImport {
                    source: "prop".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();

        let host_ids = ["host-1", "host-2", "host-3"];
        let sess_ids = ["s0", "s1", "s2", "s3", "s4"];
        let mut active_hosts: BTreeSet<String> = BTreeSet::new();
        for h in host_ids {
            client
                .save_host(Host {
                    id: h.into(),
                    host: format!("{h}.ts.net"),
                    port: 22,
                    username: "u".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                })
                .await
                .unwrap();
            active_hosts.insert(h.into());
        }

        // Track catalog state per host and monotonic read notice IDs (U5).
        #[derive(Clone)]
        struct SimSession {
            archived: bool,
            child: bool,
        }
        let mut sim_catalogs: BTreeMap<String, BTreeMap<String, SimSession>> = BTreeMap::new();
        let mut rev_counter = 1u64;
        let mut read_forever: BTreeSet<String> = BTreeSet::new();
        let mut notice_seq = 1u64;
        let mut rng: u64 = 0x5EED_CAFE_BABE_1234;
        let next_u64 = |state: &mut u64| -> u64 {
            *state ^= *state << 13;
            *state ^= *state >> 7;
            *state ^= *state << 17;
            *state
        };

        let assert_invariants = |client: &Arc<ClientCore>,
                                 read_forever: &mut BTreeSet<String>,
                                 step: usize| {
            let snap = client.snapshot();
            let saved_hosts: BTreeSet<&str> = snap.hosts.iter().map(|h| h.id.as_str()).collect();
            let mut sum_listable = 0u32;
            for ws in &snap.host_connections {
                let is_saved = saved_hosts.contains(ws.host_id.as_str());
                let mut ws_sum = 0u32;
                for s in &ws.sessions {
                    if !is_saved || s.archived || s.delegated_child {
                        assert_eq!(
                            s.unread_count, 0,
                            "step {step}: non-listable session {}/{} has unread {}",
                            ws.host_id, s.id, s.unread_count
                        );
                    } else {
                        ws_sum = ws_sum.saturating_add(s.unread_count);
                    }
                }
                if is_saved {
                    sum_listable = sum_listable.saturating_add(ws_sum);
                    let card = snap
                        .control_room
                        .hosts
                        .iter()
                        .find(|h| h.host_id == ws.host_id)
                        .expect("saved host present in control room");
                    assert_eq!(
                        card.unread_count, ws_sum,
                        "step {step}: host card unread != sum of listable rows for {}",
                        ws.host_id
                    );
                }
            }
            let sum_control_hosts: u32 =
                snap.control_room.hosts.iter().map(|h| h.unread_count).sum();
            assert_eq!(
                snap.unread_total, sum_listable,
                "step {step}: unread_total != sum of listable session badges"
            );
            assert_eq!(
                snap.control_room.unread_count, snap.unread_total,
                "step {step}: control_room.unread_count != unread_total"
            );
            assert_eq!(
                snap.control_room.unread_count, sum_control_hosts,
                "step {step}: control_room.unread_count != sum(hosts[i].unread_count)"
            );
            // U5 monotonic read: once read, a notice ID never reverts to unread.
            for notice in client.notifications() {
                if notice.read {
                    read_forever.insert(notice.id);
                } else {
                    assert!(
                        !read_forever.contains(&notice.id),
                        "step {step}: notice {} reverted from read to unread!",
                        notice.id
                    );
                }
            }
        };

        for step in 0..300usize {
            let op = next_u64(&mut rng) % 10;
            let host = host_ids[(next_u64(&mut rng) as usize) % host_ids.len()];
            let sess = sess_ids[(next_u64(&mut rng) as usize) % sess_ids.len()];

            match op {
                0..=3 => {
                    // Deliver push to saved host (may be before catalog, active, archived, child, or unknown).
                    if active_hosts.contains(host) {
                        notice_seq += 1;
                        let id = format!("{host}/{:064x}", notice_seq);
                        let _ = client
                            .receive_push(
                                id,
                                crate::AgentNoticeKind::Completed,
                                sess.into(),
                                (notice_seq * 10) as i64,
                            )
                            .await;
                    }
                }
                4..=5 => {
                    // Mutate catalog (add / archive / unarchive / child / delete) and install on runtime.
                    if active_hosts.contains(host) {
                        let entry = sim_catalogs.entry(host.into()).or_default();
                        let sub = next_u64(&mut rng) % 4;
                        match sub {
                            0 => {
                                entry.insert(
                                    sess.into(),
                                    SimSession {
                                        archived: false,
                                        child: false,
                                    },
                                );
                            }
                            1 => {
                                entry.insert(
                                    sess.into(),
                                    SimSession {
                                        archived: true,
                                        child: false,
                                    },
                                );
                            }
                            2 => {
                                entry.insert(
                                    sess.into(),
                                    SimSession {
                                        archived: false,
                                        child: true,
                                    },
                                );
                            }
                            _ => {
                                entry.remove(sess);
                            }
                        }
                        rev_counter += 1;
                        let records: Vec<kite_agent::sessions::Record> = entry
                            .iter()
                            .map(|(sid, st)| {
                                let mut r = kite_agent::sessions::Record::draft(
                                    sid.clone(),
                                    "codex".into(),
                                    format!("Title {sid}"),
                                    None,
                                    rev_counter as i64,
                                );
                                r.archived = st.archived;
                                if st.child {
                                    r.delegation = Some(
                                        serde_json::from_value(serde_json::json!({
                                            "parent": {"machine": host, "sessionId": "s0"},
                                            "policy": "auto"
                                        }))
                                        .unwrap(),
                                    );
                                }
                                r
                            })
                            .collect();
                        let runtime = client.runtime(host).unwrap();
                        runtime
                            .install_catalog(
                                host,
                                &kite_agent::sessions::Catalog {
                                    revision: rev_counter,
                                    now_ms: rev_counter as i64,
                                    sessions: records.clone(),
                                },
                            )
                            .unwrap();
                        runtime.update(|s| {
                            s.sessions = sessions::views(&records, &[], s.session_sort);
                        });
                    }
                }
                6 => {
                    // Toggle set_viewing (U4).
                    let visible = (next_u64(&mut rng) % 2) == 0;
                    let _ = client.set_viewing(host.into(), sess.into(), visible).await;
                }
                7 => {
                    // Mark one session read.
                    let _ = client
                        .mark_session_notifications_read(host.into(), sess.into())
                        .await;
                }
                8 => {
                    // Mark all read.
                    let _ = client.mark_all_notifications_read().await;
                }
                _ => {
                    // Remove or re-add host-3 to exercise remove_host hygiene.
                    let target = "host-3";
                    if active_hosts.contains(target) {
                        client.remove_host(target.into()).await.unwrap();
                        active_hosts.remove(target);
                        sim_catalogs.remove(target);
                    } else {
                        client
                            .save_host(Host {
                                id: target.into(),
                                host: "host-3.ts.net".into(),
                                port: 22,
                                username: "u".into(),
                                terminal_path: None,
                                stream_host: None,
                                sunshine_port: 47989,
                            })
                            .await
                            .unwrap();
                        active_hosts.insert(target.into());
                    }
                }
            }
            assert_invariants(&client, &mut read_forever, step);
        }
    }

    #[tokio::test]
    async fn initialize_self_heals_stuck_notifications_and_set_viewing_and_pending_invariants_hold()
    {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::open(dir.path()).unwrap();
        // Save host-a (host-removed is intentionally NOT saved -> removed host).
        let mut data = store.data().clone();
        data.hosts.push(Host {
            id: "host-a".into(),
            host: "alpha.ts.net".into(),
            port: 22,
            username: "u".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        });
        data.selected_host = Some("host-a".into());
        store.commit(data).unwrap();

        // Persist cached catalog for host-a with active, archived, and child sessions.
        let active = kite_agent::sessions::Record::draft(
            "s-active".into(),
            "codex".into(),
            String::new(), // untitled -> Inbox must keep "" (never raw hex ID)
            None,
            10,
        );
        let mut archived = kite_agent::sessions::Record::draft(
            "s-archived".into(),
            "codex".into(),
            "Old".into(),
            None,
            9,
        );
        archived.archived = true;
        let mut child = kite_agent::sessions::Record::draft(
            "s-child".into(),
            "codex".into(),
            "Child".into(),
            None,
            8,
        );
        child.delegation = Some(
            serde_json::from_value(serde_json::json!({
                "parent": {"machine": "host-a", "sessionId": "s-active"},
                "policy": "auto"
            }))
            .unwrap(),
        );
        store
            .write_document(
                "sessions",
                &serde_json::json!({
                    "catalogs": { "host-a": [active, archived, child] },
                    "selected": { "host-a": "s-active" },
                    "revisions": { "host-a": 1 }
                }),
            )
            .unwrap();

        // Seed a stuck notifications.json with unread notices for every orphan category + 1 valid active session.
        let make_notice = |host: &str, hex: &str, sess: &str, ts: i64| {
            serde_json::json!({
                "id": format!("{host}/{}", hex.repeat(64)),
                "host_id": host,
                "host_label": host,
                "session_id": sess,
                "title": "stuck",
                "kind": "completed",
                "created_ms": ts,
                "read": false,
                "alerted": false,
                "verified": true
            })
        };
        store
            .write_document(
                "notifications",
                &serde_json::json!({
                    "version": 1,
                    "cursors": { "host-a": "n:5", "host-removed": "n:2" },
                    "items": [
                        make_notice("host-removed", "1", "s-orphan", 1),
                        make_notice("host-a", "2", "s-deleted", 2),
                        make_notice("host-a", "3", "s-archived", 3),
                        make_notice("host-a", "4", "s-child", 4),
                        make_notice("host-a", "5", "s-active", 5),
                    ]
                }),
            )
            .unwrap();
        drop(store);

        // Launch client: initialize() must self-heal stuck counts immediately!
        let client = ClientCore::new(Arc::new(TestSecrets), Arc::new(TestSilent));
        client
            .initialize(
                dir.path().to_path_buf(),
                "device".into(),
                LegacyImport {
                    source: "heal".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        let snap = client.snapshot();
        assert_eq!(snap.unread_total, 1);
        assert_eq!(snap.control_room.unread_count, 1);
        assert_eq!(snap.control_room.hosts[0].unread_count, 1);
        assert_eq!(
            snap.sessions
                .iter()
                .find(|s| s.id == "s-active")
                .unwrap()
                .unread_count,
            1
        );
        assert_eq!(
            snap.sessions
                .iter()
                .find(|s| s.id == "s-archived")
                .unwrap()
                .unread_count,
            0
        );
        let notices = client.notifications();
        // Removed host & delegated child notices were pruned; deleted & archived were marked read.
        assert!(!notices.iter().any(|n| n.host_id == "host-removed"));
        assert!(!notices.iter().any(|n| n.session_id == "s-child"));
        assert!(
            notices
                .iter()
                .find(|n| n.session_id == "s-deleted")
                .unwrap()
                .read
        );
        assert!(
            notices
                .iter()
                .find(|n| n.session_id == "s-archived")
                .unwrap()
                .read
        );

        // U4 set_viewing: opening conversation auto-acks existing AND arriving notices!
        client
            .set_viewing("host-a".into(), "s-active".into(), true)
            .await
            .unwrap();
        assert_eq!(client.snapshot().unread_total, 0);
        let arriving = client
            .receive_push(
                format!("host-a/{}", "6".repeat(64)),
                crate::AgentNoticeKind::Completed,
                "s-active".into(),
                6,
            )
            .await
            .unwrap();
        assert!(arriving.read && arriving.alerted);
        assert_eq!(client.snapshot().unread_total, 0);

        // Unviewing resumes counting new notices.
        client
            .set_viewing("host-a".into(), "s-active".into(), false)
            .await
            .unwrap();
        let after_leave = client
            .receive_push(
                format!("host-a/{}", "7".repeat(64)),
                crate::AgentNoticeKind::Completed,
                "s-active".into(),
                7,
            )
            .await
            .unwrap();
        assert!(!after_leave.read);
        assert_eq!(client.snapshot().unread_total, 1);

        // U6 pending = Approval + Question only (Paused/Failed excluded) & empty title never leaks hex ID!
        let runtime = client.runtime("host-a").unwrap();
        runtime.update_state(|state| {
            state.snapshot.connection = ConnectionPhase::Connected;
            state.snapshot.sessions = vec![
                ConversationSession {
                    id: "deadbeef000000000000000000000001".into(),
                    provider: "codex".into(),
                    title: String::new(),
                    preview: String::new(),
                    cwd: None,
                    archived: false,
                    updated_ms: 100,
                    created_ms: 100,
                    agent_id: Some("t1".into()),
                    status: "blocked".into(),
                    recorded: true,
                    subagents: Vec::new(),
                    associated_tasks: Vec::new(),
                    subagents_error: false,
                    delegation: None,
                    delegated_child: false,
                    git_workspace: None,
                    handoff: None,
                    workflow_summary: None,
                    unread_count: 0,
                },
                ConversationSession {
                    id: "s-paused".into(),
                    provider: "codex".into(),
                    title: "Paused".into(),
                    preview: String::new(),
                    cwd: None,
                    archived: false,
                    updated_ms: 99,
                    created_ms: 99,
                    agent_id: Some("t2".into()),
                    status: "paused".into(),
                    recorded: true,
                    subagents: Vec::new(),
                    associated_tasks: Vec::new(),
                    subagents_error: false,
                    delegation: None,
                    delegated_child: false,
                    git_workspace: None,
                    handoff: None,
                    workflow_summary: None,
                    unread_count: 0,
                },
                ConversationSession {
                    id: "s-failed".into(),
                    provider: "codex".into(),
                    title: "Failed".into(),
                    preview: String::new(),
                    cwd: None,
                    archived: false,
                    updated_ms: 98,
                    created_ms: 98,
                    agent_id: Some("t3".into()),
                    status: "failed".into(),
                    recorded: true,
                    subagents: Vec::new(),
                    associated_tasks: Vec::new(),
                    subagents_error: false,
                    delegation: None,
                    delegated_child: false,
                    git_workspace: None,
                    handoff: None,
                    workflow_summary: None,
                    unread_count: 0,
                },
            ];
        });
        let snap = client.snapshot();
        assert_eq!(snap.pending_action_count, 1);
        assert_eq!(snap.pending_actions.len(), 1);
        assert_eq!(
            snap.pending_actions[0].session_id,
            "deadbeef000000000000000000000001"
        );
        assert_eq!(
            snap.pending_actions[0].session_title, "",
            "untitled session must stay empty so clients render localized placeholder"
        );
    }

    type TestGate = Arc<Mutex<Option<(Arc<Notify>, Arc<Notify>)>>>;
    type IdGateMap = Arc<Mutex<BTreeMap<String, (Arc<Notify>, Arc<Notify>)>>>;

    struct ArchiveTestPeer {
        catalog: Arc<Mutex<serde_json::Value>>,
        providers: Arc<Mutex<Vec<serde_json::Value>>>,
        seen_commands: Arc<Mutex<Vec<String>>>,
        archive_gate: TestGate,
        archive_post_commit_gates: IdGateMap,
        fail_archive: Arc<AtomicBool>,
        release_gate: TestGate,
        open_gate: TestGate,
        create_open_gate: TestGate,
    }

    impl ArchiveTestPeer {
        fn new(
            sessions: Vec<kite_agent::sessions::Record>,
            providers: Vec<serde_json::Value>,
        ) -> Self {
            Self {
                catalog: Arc::new(Mutex::new(serde_json::json!({
                    "version": 1,
                    "revision": 1,
                    "now_ms": 1000,
                    "sessions": sessions,
                }))),
                providers: Arc::new(Mutex::new(providers)),
                seen_commands: Arc::new(Mutex::new(Vec::new())),
                archive_gate: Arc::new(Mutex::new(None)),
                archive_post_commit_gates: Arc::new(Mutex::new(BTreeMap::new())),
                fail_archive: Arc::new(AtomicBool::new(false)),
                release_gate: Arc::new(Mutex::new(None)),
                open_gate: Arc::new(Mutex::new(None)),
                create_open_gate: Arc::new(Mutex::new(None)),
            }
        }

        fn default_test_providers() -> Vec<serde_json::Value> {
            vec![
                serde_json::json!({
                    "id": "codex",
                    "managed_chat": true,
                    "models": true,
                    "attachments": true,
                    "skills": true,
                    "usage": true,
                    "pause": true,
                    "terminal": true,
                    "release": true,
                }),
                serde_json::json!({
                    "id": "claude",
                    "managed_chat": false,
                    "models": false,
                    "attachments": false,
                    "skills": false,
                    "usage": false,
                    "pause": false,
                    "terminal": false,
                    "release": false,
                }),
            ]
        }

        fn gate_archive(&self) -> (Arc<Notify>, Arc<Notify>) {
            let started = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            *lock(&self.archive_gate) = Some((started.clone(), release.clone()));
            (started, release)
        }

        fn gate_archive_post_commit(&self, id: &str) -> (Arc<Notify>, Arc<Notify>) {
            let committed = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            lock(&self.archive_post_commit_gates)
                .insert(id.to_owned(), (committed.clone(), release.clone()));
            (committed, release)
        }

        fn gate_release(&self) -> (Arc<Notify>, Arc<Notify>) {
            let started = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            *lock(&self.release_gate) = Some((started.clone(), release.clone()));
            (started, release)
        }

        fn gate_open(&self) -> (Arc<Notify>, Arc<Notify>) {
            let started = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            *lock(&self.open_gate) = Some((started.clone(), release.clone()));
            (started, release)
        }

        fn gate_create_open(&self) -> (Arc<Notify>, Arc<Notify>) {
            let started = Arc::new(Notify::new());
            let release = Arc::new(Notify::new());
            *lock(&self.create_open_gate) = Some((started.clone(), release.clone()));
            (started, release)
        }
    }

    struct ArchivePeerServer {
        peer: Arc<ArchiveTestPeer>,
    }

    impl russh::server::Server for ArchivePeerServer {
        type Handler = ArchivePeerHandler;
        fn new_client(&mut self, _: Option<std::net::SocketAddr>) -> Self::Handler {
            ArchivePeerHandler {
                peer: self.peer.clone(),
                stdin_commands: BTreeMap::new(),
            }
        }
    }

    struct ArchivePeerHandler {
        peer: Arc<ArchiveTestPeer>,
        stdin_commands: BTreeMap<russh::ChannelId, (String, Vec<u8>)>,
    }

    impl russh::server::Handler for ArchivePeerHandler {
        type Error = russh::Error;

        async fn auth_none(&mut self, _: &str) -> Result<russh::server::Auth, Self::Error> {
            Ok(russh::server::Auth::Accept)
        }

        async fn auth_publickey(
            &mut self,
            _: &str,
            _: russh::server::VerifiedPublicKey<'_>,
        ) -> Result<russh::server::Auth, Self::Error> {
            Ok(russh::server::Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            _: russh::Channel<russh::server::Msg>,
            reply: russh::server::ChannelOpenHandle,
            _: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }

        async fn data(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            _: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            if let Some((_, buf)) = self.stdin_commands.get_mut(&channel) {
                buf.extend_from_slice(data);
            }
            Ok(())
        }

        async fn channel_eof(
            &mut self,
            channel: russh::ChannelId,
            session: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            let Some((kind, buf)) = self.stdin_commands.remove(&channel) else {
                return Ok(());
            };
            let req: serde_json::Value = serde_json::from_slice(&buf).unwrap_or_default();
            if kind == "catalog-write" {
                let response = {
                    let mut catalog = lock(&self.peer.catalog);
                    let cur_rev = catalog["revision"].as_u64().unwrap_or(1);
                    if req["revision"].as_u64() != Some(cur_rev) {
                        serde_json::json!({ "conflict": true })
                    } else {
                        let next_rev = cur_rev + 1;
                        catalog["sessions"] = req["sessions"].clone();
                        catalog["revision"] = serde_json::json!(next_rev);
                        catalog["now_ms"] = serde_json::json!(5000);
                        catalog.clone()
                    }
                };
                session.data(channel, response.to_string().into_bytes())?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
                session.close(channel)?;
                return Ok(());
            }
            let id = req["id"].as_str().unwrap_or("").to_string();
            let provider = req["provider"].as_str().unwrap_or("codex").to_string();
            let title = req["title"].as_str().unwrap_or("").to_string();
            let cwd = req["cwd"].as_str().map(str::to_string);
            let gate = lock(&self.peer.create_open_gate).take();
            let peer = self.peer.clone();
            let handle = session.handle();
            tokio::spawn(async move {
                if let Some((started, release)) = gate {
                    started.notify_one();
                    release.notified().await;
                }
                let payload = {
                    let mut catalog = lock(&peer.catalog);
                    let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                    let mut record = kite_agent::sessions::Record::draft(
                        id.clone(),
                        provider.clone(),
                        title,
                        cwd.clone(),
                        5000,
                    );
                    record.terminal_id = format!("term-{id}");
                    record.pane_id = format!("pane-{id}");
                    record.workspace_id = "ws-1".into();
                    let record_json = serde_json::to_value(&record).unwrap();
                    if let Some(rows) = catalog["sessions"].as_array_mut() {
                        rows.push(record_json.clone());
                    }
                    catalog["revision"] = serde_json::json!(next_rev);
                    let agent = serde_json::json!({
                        "terminal_id": format!("term-{id}"),
                        "name": provider,
                        "agent": provider,
                        "title": record.title,
                        "agent_status": "idle",
                        "workspace_id": "ws-1",
                        "tab_id": "tab-1",
                        "pane_id": format!("pane-{id}"),
                        "cwd": cwd,
                        "revision": next_rev,
                        "launch_pending": false,
                        "interactive_ready": true,
                        "agent_session": null,
                    });
                    serde_json::json!({
                        "agent": agent,
                        "record": record_json,
                        "revision": next_rev,
                    })
                };
                let _ = handle.data(channel, payload.to_string().into_bytes()).await;
                let _ = handle.exit_status_request(channel, 0).await;
                let _ = handle.eof(channel).await;
                let _ = handle.close(channel).await;
            });
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: russh::ChannelId,
            data: &[u8],
            session: &mut russh::server::Session,
        ) -> Result<(), Self::Error> {
            use std::io::Write;
            let command = String::from_utf8_lossy(data).to_string();
            lock(&self.peer.seen_commands).push(command.clone());
            session.channel_success(channel)?;

            let respond = |session: &mut russh::server::Session,
                           channel: russh::ChannelId,
                           bytes: Vec<u8>,
                           code: u32|
             -> Result<(), russh::Error> {
                if !bytes.is_empty() {
                    session.data(channel, bytes)?;
                }
                session.exit_status_request(channel, code)?;
                session.eof(channel)?;
                session.close(channel)?;
                Ok(())
            };

            if command.ends_with("api-version") {
                return respond(
                    session,
                    channel,
                    serde_json::json!({
                        "api": 1,
                        "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                        "harnessApi": 2,
                        "worktreeApi": 1,
                        "terminalBackend": "none",
                        "terminalBridgeApi": 2,
                        "configurationApi": 2,
                        "configuration": { "terminal": { "executable": null }, "sunshine": null }
                    })
                    .to_string()
                    .into_bytes(),
                    0,
                );
            }
            if command.contains("catalog-watch") {
                let catalog = lock(&self.peer.catalog).clone();
                let frame = serde_json::json!({
                    "stamp": "c".repeat(64),
                    "revision": catalog["revision"],
                    "now_ms": 1000,
                    "changed": catalog["sessions"],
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
            if command.contains("catalog-read") {
                let catalog = lock(&self.peer.catalog).clone();
                let bytes = if command.contains("--compressed") {
                    let mut out = format!(
                        "kite-catalog-v1\n{}\n{}\n",
                        "d".repeat(64),
                        catalog["now_ms"]
                    )
                    .into_bytes();
                    let mut gzip =
                        flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                    gzip.write_all(catalog.to_string().as_bytes()).unwrap();
                    out.extend_from_slice(&gzip.finish().unwrap());
                    out
                } else {
                    catalog.to_string().into_bytes()
                };
                return respond(session, channel, bytes, 0);
            }
            if command.contains("catalog-archive") {
                let id = command
                    .split("catalog-archive --id '")
                    .nth(1)
                    .and_then(|rest| rest.split('\'').next())
                    .unwrap_or("")
                    .to_string();
                let archived = command.contains("--archived true");
                let gate = lock(&self.peer.archive_gate).take();
                let post_commit_gate = lock(&self.peer.archive_post_commit_gates).remove(&id);
                let peer = self.peer.clone();
                let handle = session.handle();
                tokio::spawn(async move {
                    if let Some((started, release)) = gate {
                        started.notify_one();
                        release.notified().await;
                    }
                    if peer.fail_archive.load(Ordering::SeqCst) {
                        let _ = handle
                            .extended_data(channel, 1, b"simulated archive failure\n".to_vec())
                            .await;
                        let _ = handle.exit_status_request(channel, 1).await;
                        let _ = handle.eof(channel).await;
                        let _ = handle.close(channel).await;
                        return;
                    }
                    let payload = {
                        let mut catalog = lock(&peer.catalog);
                        let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                        let updated = catalog["sessions"]
                            .as_array_mut()
                            .and_then(|rows| {
                                rows.iter_mut()
                                    .find(|r| r["id"].as_str() == Some(id.as_str()))
                            })
                            .map(|row| {
                                row["archived"] = serde_json::json!(archived);
                                row.clone()
                            });
                        if let Some(record) = updated {
                            catalog["revision"] = serde_json::json!(next_rev);
                            serde_json::json!({ "record": record, "revision": next_rev })
                        } else {
                            serde_json::Value::Null
                        }
                    };
                    if let Some((committed, release)) = post_commit_gate {
                        committed.notify_one();
                        release.notified().await;
                    }
                    let _ = handle.data(channel, payload.to_string().into_bytes()).await;
                    let _ = handle.exit_status_request(channel, 0).await;
                    let _ = handle.eof(channel).await;
                    let _ = handle.close(channel).await;
                });
                return Ok(());
            }
            if command.contains("catalog-write") {
                self.stdin_commands
                    .insert(channel, ("catalog-write".into(), Vec::new()));
                return Ok(());
            }
            if command.contains("session-create-open") {
                self.stdin_commands
                    .insert(channel, ("session-create-open".into(), Vec::new()));
                return Ok(());
            }
            if command.contains("session-open --id '") {
                let id = command
                    .split("session-open --id '")
                    .nth(1)
                    .and_then(|rest| rest.split('\'').next())
                    .unwrap_or("")
                    .to_string();
                let gate = lock(&self.peer.open_gate).take();
                let peer = self.peer.clone();
                let handle = session.handle();
                tokio::spawn(async move {
                    if let Some((started, release)) = gate {
                        started.notify_one();
                        release.notified().await;
                    }
                    let payload = {
                        let mut catalog = lock(&peer.catalog);
                        let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                        let updated = catalog["sessions"]
                            .as_array_mut()
                            .and_then(|rows| {
                                rows.iter_mut()
                                    .find(|r| r["id"].as_str() == Some(id.as_str()))
                            })
                            .map(|row| {
                                row["terminal_id"] = serde_json::json!(format!("term-{id}"));
                                row["pane_id"] = serde_json::json!(format!("pane-{id}"));
                                row["workspace_id"] = serde_json::json!("ws-1");
                                row.clone()
                            })
                            .expect("session-open target must exist in catalog");
                        catalog["revision"] = serde_json::json!(next_rev);
                        let agent = serde_json::json!({
                            "terminal_id": format!("term-{id}"),
                            "name": updated["provider"],
                            "agent": updated["provider"],
                            "title": updated["title"],
                            "agent_status": "idle",
                            "workspace_id": "ws-1",
                            "tab_id": "tab-1",
                            "pane_id": format!("pane-{id}"),
                            "cwd": updated["cwd"],
                            "revision": next_rev,
                            "launch_pending": false,
                            "interactive_ready": true,
                            "agent_session": null,
                        });
                        serde_json::json!({
                            "agent": agent,
                            "record": updated,
                            "revision": next_rev,
                        })
                    };
                    let _ = handle.data(channel, payload.to_string().into_bytes()).await;
                    let _ = handle.exit_status_request(channel, 0).await;
                    let _ = handle.eof(channel).await;
                    let _ = handle.close(channel).await;
                });
                return Ok(());
            }
            if command.contains("session-archive-release") {
                let id = command
                    .split("session-archive-release --id '")
                    .nth(1)
                    .and_then(|rest| rest.split('\'').next())
                    .unwrap_or("")
                    .to_string();
                let gate = lock(&self.peer.release_gate).take();
                let peer = self.peer.clone();
                let handle = session.handle();
                tokio::spawn(async move {
                    if let Some((started, release)) = gate {
                        started.notify_one();
                        release.notified().await;
                    }
                    let catalog = {
                        let mut catalog = lock(&peer.catalog);
                        let next_rev = catalog["revision"].as_u64().unwrap_or(1) + 1;
                        if let Some(rows) = catalog["sessions"].as_array_mut()
                            && let Some(row) = rows
                                .iter_mut()
                                .find(|r| r["id"].as_str() == Some(id.as_str()))
                        {
                            row["archived"] = serde_json::json!(true);
                        }
                        catalog["revision"] = serde_json::json!(next_rev);
                        catalog.clone()
                    };
                    let _ = handle.data(channel, catalog.to_string().into_bytes()).await;
                    let _ = handle.exit_status_request(channel, 0).await;
                    let _ = handle.eof(channel).await;
                    let _ = handle.close(channel).await;
                });
                return Ok(());
            }
            if command.contains("backend history ") {
                return respond(session, channel, b"kite-history-pending-v1\n".to_vec(), 0);
            }
            if command.ends_with("harness-scan") {
                let providers = lock(&self.peer.providers).clone();
                return respond(
                    session,
                    channel,
                    serde_json::json!({ "providers": providers, "agents": [] })
                        .to_string()
                        .into_bytes(),
                    0,
                );
            }
            if command.contains("notifications") {
                return respond(
                    session,
                    channel,
                    serde_json::json!({
                        "node_id": "node",
                        "cursor": "node:0",
                        "reset": false,
                        "more": false,
                        "events": []
                    })
                    .to_string()
                    .into_bytes(),
                    0,
                );
            }
            respond(session, channel, b"{}\n".to_vec(), 0)
        }
    }

    struct ArchiveHostServer {
        peer: Arc<ArchiveTestPeer>,
        host: Host,
        host_key: String,
        task: JoinHandle<()>,
    }

    impl ArchiveHostServer {
        async fn start(
            id: &str,
            sessions: Vec<kite_agent::sessions::Record>,
            providers: Vec<serde_json::Value>,
        ) -> Self {
            use russh::server::Server as _;
            let keypair = kite_ssh::generate_ed25519(id).unwrap();
            let server_key =
                russh::keys::PrivateKey::from_openssh(&keypair.private_key_openssh).unwrap();
            let host_key = keypair.public_key_openssh;
            let config = Arc::new(russh::server::Config {
                keys: vec![server_key],
                ..Default::default()
            });
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let peer = Arc::new(ArchiveTestPeer::new(sessions, providers));
            let mut server = ArchivePeerServer { peer: peer.clone() };
            let task = tokio::spawn(async move {
                let _ = server.run_on_socket(config, &listener).await;
            });
            Self {
                peer,
                host: Host {
                    id: id.into(),
                    host: "127.0.0.1".into(),
                    port,
                    username: "fixture".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                },
                host_key,
                task,
            }
        }

        fn stop(self) {
            self.task.abort();
        }
    }

    struct MemSecrets(Mutex<BTreeMap<String, Vec<u8>>>);
    impl SecretStorage for MemSecrets {
        fn read(&self, name: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(lock(&self.0).get(name).cloned())
        }
        fn write(&self, name: &str, value: &[u8]) -> Result<(), String> {
            lock(&self.0).insert(name.into(), value.to_vec());
            Ok(())
        }
    }
    struct NoopObserver;
    impl Observer for NoopObserver {
        fn changed(&self, _: Snapshot) {}
    }

    type SnapshotPredicate = Box<dyn Fn(&Snapshot) -> bool + Send>;
    struct ObserverBlockTrap {
        predicate: SnapshotPredicate,
        entered: std::sync::mpsc::SyncSender<()>,
        release: std::sync::mpsc::Receiver<()>,
    }

    struct BlockingSelectionObserver {
        trap: Mutex<Option<ObserverBlockTrap>>,
    }

    impl BlockingSelectionObserver {
        fn new() -> Self {
            Self {
                trap: Mutex::new(None),
            }
        }

        fn arm_once(
            &self,
            predicate: impl Fn(&Snapshot) -> bool + Send + 'static,
        ) -> (
            std::sync::mpsc::Receiver<()>,
            std::sync::mpsc::SyncSender<()>,
        ) {
            let (entered_tx, entered_rx) = std::sync::mpsc::sync_channel(1);
            let (release_tx, release_rx) = std::sync::mpsc::sync_channel(1);
            *lock(&self.trap) = Some(ObserverBlockTrap {
                predicate: Box::new(predicate),
                entered: entered_tx,
                release: release_rx,
            });
            (entered_rx, release_tx)
        }
    }

    impl Observer for BlockingSelectionObserver {
        fn changed(&self, snapshot: Snapshot) {
            let triggered = {
                let mut slot = lock(&self.trap);
                if slot
                    .as_ref()
                    .is_some_and(|trap| (trap.predicate)(&snapshot))
                {
                    slot.take()
                } else {
                    None
                }
            };
            if let Some(trap) = triggered {
                let _ = trap.entered.send(());
                let _ = trap.release.recv_timeout(Duration::from_secs(10));
            }
        }
    }

    async fn setup_two_host_archive_client(
        sessions_a: Vec<kite_agent::sessions::Record>,
        sessions_b: Vec<kite_agent::sessions::Record>,
    ) -> (
        tempfile::TempDir,
        Arc<ClientCore>,
        ArchiveHostServer,
        ArchiveHostServer,
    ) {
        let (dir, client, host_a, host_b, _secrets) = setup_two_host_archive_client_with_options(
            sessions_a,
            sessions_b,
            false,
            Arc::new(NoopObserver),
        )
        .await;
        (dir, client, host_a, host_b)
    }

    async fn setup_two_host_archive_client_with_options(
        sessions_a: Vec<kite_agent::sessions::Record>,
        sessions_b: Vec<kite_agent::sessions::Record>,
        enable_providers: bool,
        observer: Arc<dyn Observer>,
    ) -> (
        tempfile::TempDir,
        Arc<ClientCore>,
        ArchiveHostServer,
        ArchiveHostServer,
        Arc<MemSecrets>,
    ) {
        let dir = tempfile::tempdir().unwrap();
        let providers_a = if enable_providers {
            ArchiveTestPeer::default_test_providers()
        } else {
            Vec::new()
        };
        let providers_b = if enable_providers && !sessions_b.is_empty() {
            ArchiveTestPeer::default_test_providers()
        } else {
            Vec::new()
        };
        let host_a = ArchiveHostServer::start("host-a", sessions_a.clone(), providers_a).await;
        let host_b = ArchiveHostServer::start("host-b", sessions_b.clone(), providers_b).await;
        let secrets = Arc::new(MemSecrets(Mutex::new(BTreeMap::new())));
        let client =
            ClientCore::with_auth(secrets.clone(), observer, AuthRegistry::loopback_for_test());
        client
            .initialize(
                dir.path().to_path_buf(),
                "archive-test-device".into(),
                LegacyImport {
                    source: "archive-test".into(),
                    host: Some(host_a.host.clone()),
                    trusted_keys: vec![
                        (host_a.host.address(), host_a.host_key.clone()),
                        (host_b.host.address(), host_b.host_key.clone()),
                    ],
                },
            )
            .await
            .unwrap();
        client.save_host(host_b.host.clone()).await.unwrap();
        client.connect("host-a".into()).await.unwrap();
        client.connect("host-b".into()).await.unwrap();
        until(|| {
            client.runtime("host-a").unwrap().snapshot().connection == ConnectionPhase::Connected
                && client.runtime("host-b").unwrap().snapshot().connection
                    == ConnectionPhase::Connected
                && client.runtime("host-a").unwrap().snapshot().sessions.len() == sessions_a.len()
                && client.runtime("host-b").unwrap().snapshot().sessions.len() == sessions_b.len()
        })
        .await;
        (dir, client, host_a, host_b, secrets)
    }

    #[tokio::test]
    async fn concurrent_archive_and_open_workspace_session_never_blocks_same_or_cross_host_and_latest_click_wins()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 20);
        let a3 =
            kite_agent::sessions::Record::draft("a3".into(), "codex".into(), "A3".into(), None, 10);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 25);
        let b2 =
            kite_agent::sessions::Record::draft("b2".into(), "codex".into(), "B2".into(), None, 5);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1, a2, a3], vec![b1, b2]).await;

        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a1"));

        lock(&host_a.peer.seen_commands).clear();
        let (archive_started, archive_release) = host_a.peer.gate_archive();
        let archive_client = client.clone();
        let archive_task = tokio::spawn(async move {
            archive_client
                .archive_session("host-a".into(), "a1".into(), true, None)
                .await
        });

        tokio::time::timeout(Duration::from_secs(2), archive_started.notified())
            .await
            .expect("catalog-archive did not start");

        // Optimistic update already flipped a1 -> archived and advanced to next session (host-b/b1 in workspace order: a1=30, b1=25, a2=20, a3=10, b2=5).
        let mid_snap = client.snapshot();
        assert!(
            mid_snap
                .host_connections
                .iter()
                .find(|w| w.host_id == "host-a")
                .unwrap()
                .sessions
                .iter()
                .find(|s| s.id == "a1")
                .unwrap()
                .archived,
            "a1 must be optimistically marked archived before remote RPC finishes"
        );
        assert_eq!(mid_snap.selected_host.as_deref(), Some("host-b"));
        assert_eq!(mid_snap.selected_session.as_deref(), Some("b1"));

        // Same-host open_workspace_session while host-a's archive RPC is STILL gated must return immediately!
        tokio::time::timeout(
            Duration::from_millis(500),
            client.open_workspace_session("host-a".into(), "a3".into()),
        )
        .await
        .expect("same-host open_workspace_session blocked behind in-flight archive!")
        .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a3"));

        // Cross-host open_workspace_session while host-a's archive RPC is STILL gated must also return immediately!
        tokio::time::timeout(
            Duration::from_millis(500),
            client.open_workspace_session("host-b".into(), "b2".into()),
        )
        .await
        .expect("cross-host open_workspace_session blocked behind in-flight archive!")
        .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b2"));

        // Unblock remote catalog-archive: archive succeeds without clobbering user's latest selection (host-b/b2).
        archive_release.notify_one();
        archive_task.await.unwrap().unwrap();

        let after = client.snapshot();
        assert_eq!(after.selected_host.as_deref(), Some("host-b"));
        assert_eq!(after.selected_session.as_deref(), Some("b2"));

        // Verify atomic catalog-archive was used with NO catalog-write and NO redundant trailing catalog-read!
        let cmds = lock(&host_a.peer.seen_commands).clone();
        assert!(
            cmds.iter()
                .any(|c| c.contains("catalog-archive --id 'a1' --archived true")),
            "expected atomic catalog-archive, got {cmds:?}"
        );
        assert!(
            !cmds
                .iter()
                .any(|c| c.contains("catalog-write") || c.contains("catalog-read")),
            "archive must not invoke legacy catalog-read/catalog-write or trailing sync_sessions, got {cmds:?}"
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn optimistic_archive_prevents_stale_watch_flicker_and_rolls_back_safely_on_rpc_failure()
    {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 20);
        let b2 =
            kite_agent::sessions::Record::draft("b2".into(), "codex".into(), "B2".into(), None, 10);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1.clone()], vec![b1, b2]).await;

        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        host_a.peer.fail_archive.store(true, Ordering::SeqCst);

        // Subcase A: user stays put -> stale catalog-watch must not flicker, and RPC failure rolls back BOTH archived flag and cross-host selection!
        let (started_a, release_a) = host_a.peer.gate_archive();
        let c1 = client.clone();
        let t1 = tokio::spawn(async move {
            c1.archive_session("host-a".into(), "a1".into(), true, None)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), started_a.notified())
            .await
            .expect("archive A did not start");

        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b1"));

        // Stale in-flight catalog push (with a1.archived == false) arrives mid-RPC -> pending override must prevent flicker!
        let rt_a = client.runtime("host-a").unwrap();
        let effective = rt_a
            .install_catalog(
                "host-a",
                &kite_agent::sessions::Catalog {
                    revision: 2,
                    now_ms: 2000,
                    sessions: vec![a1.clone()],
                },
            )
            .unwrap();
        assert!(
            effective.sessions[0].archived,
            "pending archive override must shield optimistic archive state from stale catalog pushes"
        );

        release_a.notify_one();
        let err = t1.await.unwrap().unwrap_err();
        assert!(err.to_string().contains("simulated archive failure"));

        let rolled_back = client.snapshot();
        assert_eq!(rolled_back.selected_host.as_deref(), Some("host-a"));
        assert_eq!(rolled_back.selected_session.as_deref(), Some("a1"));
        assert!(
            !rolled_back
                .sessions
                .iter()
                .find(|s| s.id == "a1")
                .unwrap()
                .archived,
            "a1 must roll back to archived=false on RPC failure"
        );

        // Subcase B: user explicitly clicks b2 during in-flight archive -> RPC failure rolls back a1.archived=false WITHOUT yanking user away from b2!
        let (started_b, release_b) = host_a.peer.gate_archive();
        let c2 = client.clone();
        let t2 = tokio::spawn(async move {
            c2.archive_session("host-a".into(), "a1".into(), true, None)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), started_b.notified())
            .await
            .expect("archive B did not start");

        client
            .open_workspace_session("host-b".into(), "b2".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b2"));

        release_b.notify_one();
        assert!(t2.await.unwrap().is_err());

        let final_snap = client.snapshot();
        assert_eq!(
            final_snap.selected_host.as_deref(),
            Some("host-b"),
            "failed archive rollback must NOT yank user away from newer click"
        );
        assert_eq!(final_snap.selected_session.as_deref(), Some("b2"));
        assert!(
            !final_snap
                .host_connections
                .iter()
                .find(|w| w.host_id == "host-a")
                .unwrap()
                .sessions
                .iter()
                .find(|s| s.id == "a1")
                .unwrap()
                .archived
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn cross_host_archive_switches_by_workspace_order_and_cascades_descendants_in_background()
    {
        let parent = kite_agent::sessions::Record::draft(
            "parent".into(),
            "codex".into(),
            "Parent".into(),
            None,
            30,
        );
        let peer_b = kite_agent::sessions::Record::draft(
            "peer-b".into(),
            "codex".into(),
            "Peer B".into(),
            None,
            20,
        );
        let mut child_b = kite_agent::sessions::Record::draft(
            "child-b".into(),
            "codex".into(),
            "Child B".into(),
            None,
            15,
        );
        child_b.delegation = Some(
            serde_json::from_value(serde_json::json!({
                "parent": { "machine": "host-a", "sessionId": "parent" },
                "policy": "auto"
            }))
            .unwrap(),
        );
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![parent], vec![peer_b, child_b]).await;

        client
            .open_workspace_session("host-a".into(), "parent".into())
            .await
            .unwrap();

        // Gate child-b's session-archive-release: parent archive_session MUST NOT block on it!
        let (release_started, release_unblock) = host_b.peer.gate_release();
        tokio::time::timeout(
            Duration::from_millis(800),
            client.archive_session("host-a".into(), "parent".into(), true, None),
        )
        .await
        .expect("parent archive_session must not block on background cascade_release_descendants")
        .unwrap();

        // Selection switched seamlessly across hosts to peer-b (skipping delegated child child-b).
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("peer-b")
        );

        // Background cascade task actually started releasing child-b.
        tokio::time::timeout(Duration::from_secs(2), release_started.notified())
            .await
            .expect("background cascade release did not start for child-b");
        release_unblock.notify_one();
        until(|| {
            client
                .runtime("host-b")
                .unwrap()
                .session_record("host-b", "child-b")
                .is_some_and(|r| r.archived)
        })
        .await;

        // Archiving the last remaining active session across all hosts clears selected_session to None.
        client
            .archive_session("host-b".into(), "peer-b".into(), true, None)
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_session, None);

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn cross_host_switch_skips_stop_desktop_when_idle_and_stop_desktop_times_out_on_stuck_task()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 10);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1], vec![b1]).await;

        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        let rt_a = client.runtime("host-a").unwrap();
        assert!(!rt_a.has_active_desktop());

        // Hold BOTH host-a.operations AND host-a.desktop_operations while desktop is Idle:
        // cross-host open_workspace_session must skip old.stop_desktop() completely and finish instantly!
        let _hold_ops = rt_a.operations.lock().await;
        let _hold_desktop_ops = rt_a.desktop_operations.lock().await;
        tokio::time::timeout(
            Duration::from_millis(400),
            client.open_workspace_session("host-b".into(), "b1".into()),
        )
        .await
        .expect("cross-host switch must skip stop_desktop when old host desktop is idle")
        .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b1"));
        drop(_hold_desktop_ops);
        drop(_hold_ops);

        // Now install a stuck DesktopJob on host-b that ignores cancellation and sleeps forever;
        // verify stop_desktop_inner enforces its bounded timeout and resets desktop phase to Idle!
        let rt_b = client.runtime("host-b").unwrap();
        *lock(&rt_b.desktop_stop_timeout) = Some(Duration::from_millis(120));
        let (tx, _rx) = tokio::sync::watch::channel(false);
        let stuck_task = tokio::spawn(async {
            tokio::time::sleep(Duration::from_secs(60)).await;
        });
        *rt_b.desktop_job.lock().await = Some(DesktopJob {
            cancel: tx,
            task: stuck_task,
        });
        rt_b.update(|s| s.desktop.phase = DesktopPhase::Streaming);
        assert!(rt_b.has_active_desktop());

        tokio::time::timeout(
            Duration::from_millis(800),
            client.open_workspace_session("host-a".into(), "a1".into()),
        )
        .await
        .expect("cross-host switch must not hang forever on a stuck desktop task")
        .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a1"));
        assert_eq!(rt_b.snapshot().desktop.phase, DesktopPhase::Idle);
        assert!(!rt_b.has_active_desktop());

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn catalog_archive_protocol_v9_returns_receipt_handles_unarchive_and_missing_session() {
        assert_eq!(kite_agent::composer::BACKEND_PROTOCOL, 10);
        let id = "a".repeat(32);
        let rec = kite_agent::sessions::Record::draft(
            id.clone(),
            "codex".into(),
            "Protocol v9".into(),
            None,
            42,
        );
        let (_dir, client, host_a, host_b) = setup_two_host_archive_client(vec![rec], vec![]).await;
        let conn = client.runtime("host-a").unwrap().connection().unwrap();
        let repo = kite_agent::sessions::Repository::new(&conn.ssh);

        lock(&host_a.peer.seen_commands).clear();
        let (archived, rev1) = repo.archive(&id, true).await.unwrap();
        assert_eq!(archived.id, id);
        assert!(archived.archived);
        assert_eq!(rev1, 2);

        let (unarchived, rev2) = repo.archive(&id, false).await.unwrap();
        assert_eq!(unarchived.id, id);
        assert!(!unarchived.archived);
        assert_eq!(rev2, 3);

        let err = repo.archive(&"b".repeat(32), true).await.unwrap_err();
        assert!(
            matches!(
                err,
                kite_agent::composer::Error::Invalid("session unavailable")
            ),
            "expected session unavailable, got {err:?}"
        );

        let cmds = lock(&host_a.peer.seen_commands).clone();
        assert!(
            cmds.iter()
                .any(|c| c.contains(&format!("catalog-archive --id '{id}' --archived true")))
        );
        assert!(
            cmds.iter()
                .any(|c| c.contains(&format!("catalog-archive --id '{id}' --archived false")))
        );
        assert!(
            !cmds
                .iter()
                .any(|c| c.contains("catalog-write") || c.contains("catalog-read"))
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn concurrent_notification_sync_write_and_async_flush_never_deadlocks() {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 20);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 10);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1], vec![a2]).await;

        for idx in 0..24u32 {
            let sid = if idx % 2 == 0 { "a1" } else { "a2" };
            let host = if idx % 2 == 0 { "host-a" } else { "host-b" };
            client
                .receive_push(
                    format!("{host}/{:064x}", idx + 1),
                    crate::AgentNoticeKind::Completed,
                    sid.into(),
                    i64::from(idx + 1),
                )
                .await
                .unwrap();
        }

        // Race async `flush_notifications_to` against sync `reconcile_notices` and `clear_session_notices_sync`
        // across parallel tasks; with unified lock ordering (`notifications_write_lock -> notifications -> store`)
        // this must never AB-BA deadlock.
        let base_a = client.base.clone();
        let base_b = client.base.clone();
        let base_c = client.base.clone();
        tokio::time::timeout(Duration::from_secs(4), async move {
            let t_async = tokio::spawn(async move {
                for _ in 0..20 {
                    let seq = base_a.persister.mark_notifications_dirty();
                    base_a.flush_notifications_to(seq).await.unwrap();
                }
            });
            let t_reconcile = tokio::spawn(async move {
                for _ in 0..20 {
                    base_b.reconcile_notices().unwrap();
                }
            });
            let t_clear = tokio::spawn(async move {
                for _ in 0..20 {
                    if let Some(seq) = base_c.clear_session_notices_in_memory("host-a", "a1") {
                        base_c.flush_notifications_to(seq).await.unwrap();
                    }
                    base_c.clear_session_notices_sync("host-b", "a2").unwrap();
                }
            });
            t_async.await.unwrap();
            t_reconcile.await.unwrap();
            t_clear.await.unwrap();
        })
        .await
        .expect("notification sync write and async flush deadlocked");

        assert_eq!(client.snapshot().unread_total, 0);
        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn concurrent_select_host_flush_and_save_host_never_loses_updates_on_disk() {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 10);
        let (dir, client, host_a, host_b) = setup_two_host_archive_client(vec![a1], vec![b1]).await;

        for round in 0..10u16 {
            let host_c = Host {
                id: format!("host-c-{round}"),
                host: "127.0.0.1".into(),
                port: 2200 + round,
                username: "fixture".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            };
            let target = if round % 2 == 0 { "host-a" } else { "host-b" };
            let (sel_res, save_res) = tokio::join!(
                client.select_host(target.into()),
                client.save_host(host_c.clone())
            );
            sel_res.unwrap();
            save_res.unwrap();
        }

        // Flush any remaining host metadata and verify disk reflects every saved host & latest selected_host.
        let expected_selected = client.snapshot().selected_host.clone();
        let persisted = Store::open(dir.path()).unwrap();
        assert_eq!(persisted.data().selected_host, expected_selected);
        for round in 0..10u16 {
            let expected_id = format!("host-c-{round}");
            assert!(
                persisted.data().hosts.iter().any(|h| h.id == expected_id),
                "saved host {expected_id} was lost on disk during concurrent select_host flush"
            );
        }

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn interleaved_open_workspace_session_before_optimistic_archive_or_cross_host_jump_never_clobbered()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 20);
        let a3 =
            kite_agent::sessions::Record::draft("a3".into(), "codex".into(), "A3".into(), None, 10);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 25);
        let b2 =
            kite_agent::sessions::Record::draft("b2".into(), "codex".into(), "B2".into(), None, 5);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1, a2, a3], vec![b1, b2]).await;

        // Subcase A: ForceLocalNext CAS must NOT overwrite a newer open_workspace_session(a3)
        // that arrived between snapshot capture (`pre_gen`) and `begin_optimistic_archive`.
        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        let stale_pre_gen = client.base.selection_generation.load(Ordering::SeqCst);
        client
            .open_workspace_session("host-a".into(), "a3".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a3"));

        let rt_a = client.runtime("host-a").unwrap();
        let plan = rt_a
            .begin_optimistic_archive(
                "a1".into(),
                true,
                sessions::OptimisticSelectionAction::ForceLocalNext {
                    target: Some("a2".into()),
                    expected_pre_gen: stale_pre_gen,
                },
            )
            .await
            .unwrap();
        assert!(!plan.actually_switched_local);
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a3"),
            "stale ForceLocalNext must not clobber concurrent open_workspace_session(a3)"
        );
        let post_gen = plan.post_selection_gen;
        rt_a.finish_optimistic_archive(plan, "a1".into(), true, post_gen)
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a3"));

        // Subcase B: Cross-host jump CAS when `open_workspace_session(host-b, b2)` arrives while
        // `archive_session(host-a, a2)` is paused awaiting `retire_session_chat_clients` (before cross-host jump to b1!).
        // First archive a3 so a2 is the only active session on host-a (making cross_host_target = host-b/b1).
        client
            .archive_session("host-a".into(), "a3".into(), true, None)
            .await
            .unwrap();
        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a2"));

        // Hold rt_a.chat_clients so `begin_optimistic_archive` pauses right inside `retire_session_chat_clients`,
        // AFTER advancing local selection and BEFORE `ClientCore::archive_session` attempts cross-host jump to b1.
        let hold_chat = rt_a.chat_clients.lock().await;
        let archive_client = client.clone();
        let archive_task = tokio::spawn(async move {
            archive_client
                .archive_session("host-a".into(), "a2".into(), true, None)
                .await
        });

        // Wait until `begin_optimistic_archive` has marked `a2` optimistically archived and paused on `chat_clients`.
        until(|| {
            rt_a.session_record("host-a", "a2")
                .is_some_and(|r| r.archived)
        })
        .await;

        // Now user/client clicks `host-b/b2` (different from `cross_host_target` `host-b/b1`!).
        client
            .open_workspace_session("host-b".into(), "b2".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b2"));

        // Unblock `retire_session_chat_clients` and let `archive_session` proceed to its cross-host jump check.
        drop(hold_chat);
        archive_task.await.unwrap().unwrap();

        assert_eq!(
            client.snapshot().selected_host.as_deref(),
            Some("host-b"),
            "cross-host archive must not override user selection"
        );
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("b2"),
            "cross-host archive jump to b1 must be skipped after concurrent open_workspace_session(b2)"
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn dropped_optimistic_archive_plan_cleans_override_and_archive_locks_reclaim_idle_entries()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 10);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1], vec![b1]).await;

        let rt_a = client.runtime("host-a").unwrap();
        let pre_gen = client.base.selection_generation.load(Ordering::SeqCst);
        let plan = rt_a
            .begin_optimistic_archive(
                "a1".into(),
                true,
                sessions::OptimisticSelectionAction::AdvanceLocal {
                    expected_pre_gen: pre_gen,
                },
            )
            .await
            .unwrap();
        assert!(
            lock(&client.base.session_book)
                .pending_archive_overrides
                .contains_key(&("host-a".into(), "a1".into()))
        );
        assert!(rt_a.session_record("host-a", "a1").unwrap().archived);

        // Dropping the plan before `finish_optimistic_archive` (simulated cancellation) must
        // automatically remove the override and roll back `record.archived`.
        drop(plan);
        assert!(
            !lock(&client.base.session_book)
                .pending_archive_overrides
                .contains_key(&("host-a".into(), "a1".into())),
            "OptimisticArchivePlan Drop guard must remove pending override on cancellation"
        );
        assert!(
            !rt_a.session_record("host-a", "a1").unwrap().archived,
            "OptimisticArchivePlan Drop guard must restore archived=false on cancellation"
        );

        // Completing a normal archive_session must reclaim the idle entry from `archive_locks`.
        client
            .archive_session("host-a".into(), "a1".into(), true, None)
            .await
            .unwrap();
        assert!(
            lock(&client.base.archive_locks).is_empty(),
            "idle archive_locks entry must be reclaimed after lock guard drops"
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn archive_session_with_preferred_next_switches_atomically_and_rolls_back_unless_user_switched()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 40);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 30);
        let a3 =
            kite_agent::sessions::Record::draft("a3".into(), "codex".into(), "A3".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 35);
        let b2 =
            kite_agent::sessions::Record::draft("b2".into(), "codex".into(), "B2".into(), None, 10);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1, a2, a3], vec![b1, b2]).await;

        // Workspace order is [a1(40), b1(35), a2(30), a3(20), b2(10)], so Core's default
        // next_workspace_session after archiving a1 would be host-b/b1.
        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        host_a.peer.fail_archive.store(true, Ordering::SeqCst);

        // Subcase A1: Same-host preferred_next (a3) honored atomically; RPC failure restores a1.
        let (started_a1, release_a1) = host_a.peer.gate_archive();
        let c1 = client.clone();
        let t1 = tokio::spawn(async move {
            c1.archive_session(
                "host-a".into(),
                "a1".into(),
                true,
                Some(ConversationKey::new("host-a", "a3")),
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(2), started_a1.notified())
            .await
            .expect("archive A1 did not start");
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a3"),
            "archive_session must honor same-host preferred_next over default workspace order"
        );
        release_a1.notify_one();
        assert!(t1.await.unwrap().is_err());
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a1"),
            "failed same-host archive with preferred_next must roll back selection to a1"
        );
        assert!(
            !client
                .runtime("host-a")
                .unwrap()
                .session_record("host-a", "a1")
                .unwrap()
                .archived
        );

        // Subcase A2: Cross-host preferred_next (host-b/b2) honored atomically; RPC failure restores (host-a, a1).
        let (started_a2, release_a2) = host_a.peer.gate_archive();
        let c2 = client.clone();
        let t2 = tokio::spawn(async move {
            c2.archive_session(
                "host-a".into(),
                "a1".into(),
                true,
                Some(ConversationKey::new("host-b", "b2")),
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(2), started_a2.notified())
            .await
            .expect("archive A2 did not start");
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("b2"),
            "archive_session must honor cross-host preferred_next over default workspace order"
        );
        release_a2.notify_one();
        assert!(t2.await.unwrap().is_err());
        assert_eq!(
            client.snapshot().selected_host.as_deref(),
            Some("host-a"),
            "failed cross-host archive with preferred_next must roll back host to host-a"
        );
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a1"),
            "failed cross-host archive with preferred_next must roll back session to a1"
        );
        assert!(
            !client
                .runtime("host-a")
                .unwrap()
                .session_record("host-a", "a1")
                .unwrap()
                .archived
        );

        // Subcase B: User switches to (host-a, a2) while cross-host archive is in flight;
        // RPC failure rolls back a1.archived=false ONLY and keeps user on (host-a, a2).
        let (started_b, release_b) = host_a.peer.gate_archive();
        let c3 = client.clone();
        let t3 = tokio::spawn(async move {
            c3.archive_session(
                "host-a".into(),
                "a1".into(),
                true,
                Some(ConversationKey::new("host-b", "b2")),
            )
            .await
        });
        tokio::time::timeout(Duration::from_secs(2), started_b.notified())
            .await
            .expect("archive B did not start");
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b2"));

        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a2"));

        release_b.notify_one();
        assert!(t3.await.unwrap().is_err());
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a2"),
            "failed archive rollback must NOT yank user away from concurrent open_workspace_session"
        );
        assert!(
            !client
                .runtime("host-a")
                .unwrap()
                .session_record("host-a", "a1")
                .unwrap()
                .archived
        );

        // Subcase C: Self/invalid preferred_next falls back cleanly to next_workspace_session (host-b/b1).
        host_a.peer.fail_archive.store(false, Ordering::SeqCst);
        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        client
            .archive_session(
                "host-a".into(),
                "a1".into(),
                true,
                Some(ConversationKey::new("host-a", "a1")),
            )
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b1"));

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn delayed_resume_and_create_session_never_clobber_concurrent_open_workspace_session() {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 25);
        let (_dir, client, host_a, host_b, _secrets) = setup_two_host_archive_client_with_options(
            vec![a1, a2],
            vec![b1],
            true,
            Arc::new(NoopObserver),
        )
        .await;

        let rt_a = client.runtime("host-a").unwrap();
        until(|| rt_a.snapshot().providers.iter().any(|p| p.id == "codex")).await;

        // Subcase A: Delayed resume_session("host-a", "a1") vs concurrent open_workspace_session("host-a", "a2").
        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();
        let (open_started, open_release) = host_a.peer.gate_open();
        let resume_client = client.clone();
        let resume_task = tokio::spawn(async move {
            resume_client
                .resume_session("host-a".into(), "a1".into())
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), open_started.notified())
            .await
            .expect("session-open did not start");

        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("a2"));

        open_release.notify_one();
        resume_task.await.unwrap().unwrap();

        assert!(
            rt_a.snapshot()
                .agents
                .iter()
                .any(|a| a.terminal_id == "term-a1"),
            "delayed resume_session must still install the live agent"
        );
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("a2"),
            "delayed resume_session must NOT clobber concurrent open_workspace_session(a2)"
        );
        assert_eq!(
            lock(&client.base.session_book)
                .selected
                .get("host-a")
                .cloned()
                .flatten()
                .as_deref(),
            Some("a2"),
            "delayed resume_session must NOT overwrite session_book.selected"
        );

        // Subcase B: Delayed create_session("host-a", "codex", ...) vs concurrent cross-host open_workspace_session("host-b", "b1").
        let (create_started, create_release) = host_a.peer.gate_create_open();
        let create_client = client.clone();
        let create_task = tokio::spawn(async move {
            create_client
                .create_session(
                    "host-a".into(),
                    "codex".into(),
                    "/tmp".into(),
                    "Delayed Created".into(),
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), create_started.notified())
            .await
            .expect("session-create-open did not start");

        client
            .open_workspace_session("host-b".into(), "b1".into())
            .await
            .unwrap();
        assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-b"));
        assert_eq!(client.snapshot().selected_session.as_deref(), Some("b1"));

        create_release.notify_one();
        create_task.await.unwrap().unwrap();

        assert!(
            rt_a.snapshot()
                .sessions
                .iter()
                .any(|s| s.title == "Delayed Created"),
            "delayed create_session must still install the created session in host-a catalog"
        );
        assert_eq!(
            client.snapshot().selected_host.as_deref(),
            Some("host-b"),
            "delayed create_session must NOT yank user back to host-a"
        );
        assert_eq!(
            client.snapshot().selected_session.as_deref(),
            Some("b1"),
            "delayed create_session must NOT clobber concurrent cross-host open_workspace_session(b1)"
        );
        assert_eq!(
            lock(&client.base.session_book)
                .selected
                .get("host-a")
                .cloned()
                .flatten()
                .as_deref(),
            Some("a2"),
            "delayed create_session must NOT clobber host-a remembered selection"
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test]
    async fn out_of_order_archive_receipts_and_same_revision_full_catalog_never_undo_archive() {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 20);
        let a3 =
            kite_agent::sessions::Record::draft("a3".into(), "codex".into(), "A3".into(), None, 10);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 5);
        let (_dir, client, host_a, host_b) =
            setup_two_host_archive_client(vec![a1.clone(), a2.clone(), a3.clone()], vec![b1]).await;
        let rt_a = client.runtime("host-a").unwrap();

        // Subcase A: a1 commits at server rev 2 (receipt gated in flight), then a2 commits at
        // server rev 3 and returns FIRST; releasing a1@2 must keep BOTH a1 and a2 archived.
        let (a1_committed, a1_release) = host_a.peer.gate_archive_post_commit("a1");
        let c1 = client.clone();
        let a1_task = tokio::spawn(async move {
            c1.archive_session("host-a".into(), "a1".into(), true, None)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), a1_committed.notified())
            .await
            .expect("a1 archive did not commit on server");

        client
            .archive_session("host-a".into(), "a2".into(), true, None)
            .await
            .unwrap();
        {
            let book = lock(&client.base.session_book);
            assert_eq!(
                book.revisions.get("host-a").copied(),
                Some(1),
                "single-record receipt for a2@3 must NOT bump full-catalog revisions[host-a]"
            );
            assert_eq!(book.record_revision("host-a", "a2"), 3);
        }

        a1_release.notify_one();
        a1_task.await.unwrap().unwrap();
        assert!(
            rt_a.session_record("host-a", "a1").unwrap().archived,
            "out-of-order a1@2 receipt after a2@3 must NOT undo a1.archived"
        );
        assert!(rt_a.session_record("host-a", "a2").unwrap().archived);
        {
            let book = lock(&client.base.session_book);
            assert!(book.pending_archive_overrides.is_empty());
            assert_eq!(book.revisions.get("host-a").copied(), Some(1));
            assert_eq!(book.record_revision("host-a", "a1"), 2);
            assert_eq!(book.record_revision("host-a", "a2"), 3);
        }

        // Subcase B1: An older full catalog @2 (with stale a2.archived=false) must NOT revert
        // a2 whose confirmed single-record revision is 3.
        let mut a1_rev2 = a1.clone();
        a1_rev2.archived = true;
        let stale_full_rev2 = kite_agent::sessions::Catalog {
            revision: 2,
            now_ms: 2000,
            sessions: vec![a1_rev2.clone(), a2.clone(), a3.clone()],
        };
        let merged_rev2 = rt_a.install_catalog("host-a", &stale_full_rev2).unwrap();
        assert!(
            merged_rev2
                .sessions
                .iter()
                .find(|r| r.id == "a2")
                .unwrap()
                .archived,
            "full catalog @2 must preserve newer single-record a2@3"
        );
        {
            let book = lock(&client.base.session_book);
            assert_eq!(book.revisions.get("host-a").copied(), Some(2));
            assert_eq!(book.record_revision("host-a", "a1"), 0);
            assert_eq!(book.record_revision("host-a", "a2"), 3);
        }

        // Subcase B2: Same-revision full catalog @3 (with updated a1 title) MUST be merged rather
        // than dropped as stale, and subsumed per-record revisions must be pruned.
        let mut a1_rev3 = a1_rev2;
        a1_rev3.title = "Updated at rev 3".into();
        let mut a2_rev3 = a2.clone();
        a2_rev3.archived = true;
        let full_rev3 = kite_agent::sessions::Catalog {
            revision: 3,
            now_ms: 3000,
            sessions: vec![a1_rev3.clone(), a2_rev3.clone(), a3.clone()],
        };
        let merged_rev3 = rt_a.install_catalog("host-a", &full_rev3).unwrap();
        assert_eq!(
            merged_rev3
                .sessions
                .iter()
                .find(|r| r.id == "a1")
                .unwrap()
                .title,
            "Updated at rev 3"
        );
        assert!(rt_a.session_record("host-a", "a1").unwrap().archived);
        assert!(rt_a.session_record("host-a", "a2").unwrap().archived);
        {
            let book = lock(&client.base.session_book);
            assert_eq!(book.revisions.get("host-a").copied(), Some(3));
            assert!(!book.record_revisions.contains_key("host-a"));
        }

        // Subcase C: Full catalog @5 arrives BEFORE late a3@4 receipt while a3 override is still
        // pending; releasing late a3@4 must keep a3 archived and preserve rev 5 fields.
        let (a3_committed, a3_release) = host_a.peer.gate_archive_post_commit("a3");
        let c3 = client.clone();
        let a3_task = tokio::spawn(async move {
            c3.archive_session("host-a".into(), "a3".into(), true, None)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), a3_committed.notified())
            .await
            .expect("a3 archive did not commit on server");

        let mut a3_rev5 = a3.clone();
        a3_rev5.archived = true;
        a3_rev5.title = "Server rev 5".into();
        rt_a.install_catalog(
            "host-a",
            &kite_agent::sessions::Catalog {
                revision: 5,
                now_ms: 5000,
                sessions: vec![a1_rev3, a2_rev3, a3_rev5],
            },
        )
        .unwrap();

        a3_release.notify_one();
        a3_task.await.unwrap().unwrap();
        let final_a3 = rt_a.session_record("host-a", "a3").unwrap();
        assert!(
            final_a3.archived,
            "late a3@4 receipt after full catalog @5 must preserve a3.archived=true"
        );
        assert_eq!(
            final_a3.title, "Server rev 5",
            "late a3@4 receipt must not overwrite newer fields from full catalog @5"
        );

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn observer_interleaved_open_workspace_session_wins_in_memory_disk_and_cold_restart_for_resume_and_create()
     {
        let a1 =
            kite_agent::sessions::Record::draft("a1".into(), "codex".into(), "A1".into(), None, 30);
        let a2 =
            kite_agent::sessions::Record::draft("a2".into(), "codex".into(), "A2".into(), None, 20);
        let b1 =
            kite_agent::sessions::Record::draft("b1".into(), "codex".into(), "B1".into(), None, 10);
        let observer = Arc::new(BlockingSelectionObserver::new());
        let (dir, client, host_a, host_b, secrets) = setup_two_host_archive_client_with_options(
            vec![a1, a2],
            vec![b1],
            true,
            observer.clone(),
        )
        .await;
        let rt_a = client.runtime("host-a").unwrap();
        until(|| {
            let providers = rt_a.snapshot().providers;
            providers.iter().any(|p| p.id == "codex") && providers.iter().any(|p| p.id == "claude")
        })
        .await;

        let assert_memory_disk_and_cold_restart = |expected_session: &str| {
            let dir_path = dir.path().to_path_buf();
            let secrets = secrets.clone();
            let client = client.clone();
            let expected = expected_session.to_owned();
            async move {
                assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
                assert_eq!(
                    client.snapshot().selected_session.as_deref(),
                    Some(expected.as_str()),
                    "in-memory snapshot must retain concurrent open_workspace_session({expected})"
                );
                let disk_book: sessions::SessionBook = Store::open(&dir_path)
                    .unwrap()
                    .read_document("sessions")
                    .unwrap()
                    .expect("sessions document must exist on disk");
                assert_eq!(
                    disk_book
                        .selected
                        .get("host-a")
                        .cloned()
                        .flatten()
                        .as_deref(),
                    Some(expected.as_str()),
                    "on-disk SessionBook.selected must NOT be overwritten by older returning call"
                );
                let reopened = ClientCore::with_auth(
                    secrets,
                    Arc::new(NoopObserver),
                    AuthRegistry::loopback_for_test(),
                );
                reopened
                    .initialize(
                        dir_path,
                        "archive-test-device".into(),
                        LegacyImport {
                            source: "cold-restart".into(),
                            host: None,
                            trusted_keys: Vec::new(),
                        },
                    )
                    .await
                    .unwrap();
                assert_eq!(reopened.snapshot().selected_host.as_deref(), Some("host-a"));
                assert_eq!(
                    reopened.snapshot().selected_session.as_deref(),
                    Some(expected.as_str()),
                    "cold-restarted ClientCore must restore {expected} from disk"
                );
            }
        };

        // Case 1: `resume_session("host-a", "a1")` publishes snapshot selecting `a1` and blocks
        // inside the observer callback; concurrent `open_workspace_session("host-a", "a2")`
        // completes while blocked; releasing `resume_session` must leave `a2` in memory, on disk,
        // and after cold restart.
        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();
        let (entered_resume, release_resume) = observer.arm_once(|snap| {
            snap.selected_host.as_deref() == Some("host-a")
                && snap.selected_session.as_deref() == Some("a1")
                && snap.agents.iter().any(|a| a.terminal_id == "term-a1")
        });
        let resume_client = client.clone();
        let resume_task = tokio::spawn(async move {
            resume_client
                .resume_session("host-a".into(), "a1".into())
                .await
        });
        tokio::task::spawn_blocking(move || {
            entered_resume
                .recv_timeout(Duration::from_secs(5))
                .expect("resume_session observer callback did not fire");
        })
        .await
        .unwrap();

        // Concurrent same-host click while resume_session is blocked in its observer callback.
        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();

        release_resume.send(()).unwrap();
        resume_task.await.unwrap().unwrap();
        assert_memory_disk_and_cold_restart("a2").await;

        // Case 2: Managed `create_session("host-a", "codex", ...)` (`finish_activated_session`)
        // blocks inside its observer callback; concurrent `open_workspace_session("host-a", "a2")`
        // completes while blocked; releasing `create_session` must leave `a2` everywhere.
        let (entered_create, release_create) = observer.arm_once(|snap| {
            snap.selected_host.as_deref() == Some("host-a")
                && snap
                    .sessions
                    .iter()
                    .find(|s| s.title == "Interleaved Managed")
                    .is_some_and(|s| snap.selected_session.as_deref() == Some(s.id.as_str()))
        });
        let create_client = client.clone();
        let create_task = tokio::spawn(async move {
            create_client
                .create_session(
                    "host-a".into(),
                    "codex".into(),
                    "/tmp".into(),
                    "Interleaved Managed".into(),
                )
                .await
        });
        tokio::task::spawn_blocking(move || {
            entered_create
                .recv_timeout(Duration::from_secs(5))
                .expect("managed create_session observer callback did not fire");
        })
        .await
        .unwrap();

        client
            .open_workspace_session("host-a".into(), "a2".into())
            .await
            .unwrap();

        release_create.send(()).unwrap();
        create_task.await.unwrap().unwrap();
        assert!(
            rt_a.snapshot()
                .sessions
                .iter()
                .any(|s| s.title == "Interleaved Managed")
        );
        assert_memory_disk_and_cold_restart("a2").await;

        // Case 3: Non-managed `create_session("host-a", "claude", ...)` (`create_with_handoff`
        // branch) blocks inside its observer callback; concurrent `open_workspace_session("host-a", "a1")`
        // completes while blocked; releasing `create_session` must leave `a1` everywhere.
        let (entered_claude, release_claude) = observer.arm_once(|snap| {
            snap.selected_host.as_deref() == Some("host-a")
                && snap
                    .sessions
                    .iter()
                    .find(|s| s.title == "Interleaved Draft")
                    .is_some_and(|s| snap.selected_session.as_deref() == Some(s.id.as_str()))
        });
        let claude_client = client.clone();
        let claude_task = tokio::spawn(async move {
            claude_client
                .create_session(
                    "host-a".into(),
                    "claude".into(),
                    "/tmp".into(),
                    "Interleaved Draft".into(),
                )
                .await
        });
        tokio::task::spawn_blocking(move || {
            entered_claude
                .recv_timeout(Duration::from_secs(5))
                .expect("non-managed create_session observer callback did not fire");
        })
        .await
        .unwrap();

        client
            .open_workspace_session("host-a".into(), "a1".into())
            .await
            .unwrap();

        release_claude.send(()).unwrap();
        claude_task.await.unwrap().unwrap();
        assert!(
            rt_a.snapshot()
                .sessions
                .iter()
                .any(|s| s.title == "Interleaved Draft")
        );
        assert_memory_disk_and_cold_restart("a1").await;

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn same_generation_toctou_background_selectors_never_clobber_open_workspace_session() {
        // Order on host-a: [A(30), C(20), B(10)] so external archive of A computes successor C.
        let a =
            kite_agent::sessions::Record::draft("A".into(), "codex".into(), "A".into(), None, 30);
        let c =
            kite_agent::sessions::Record::draft("C".into(), "codex".into(), "C".into(), None, 20);
        let b =
            kite_agent::sessions::Record::draft("B".into(), "codex".into(), "B".into(), None, 10);
        let d =
            kite_agent::sessions::Record::draft("D".into(), "codex".into(), "D".into(), None, 5);
        let (dir, client, host_a, host_b, secrets) = setup_two_host_archive_client_with_options(
            vec![a.clone(), c.clone(), b.clone()],
            vec![d],
            false,
            Arc::new(NoopObserver),
        )
        .await;
        let rt_a = client.runtime("host-a").unwrap();

        let assert_memory_disk_and_cold_restart = |expected_session: &str| {
            let dir_path = dir.path().to_path_buf();
            let secrets = secrets.clone();
            let client = client.clone();
            let expected = expected_session.to_owned();
            async move {
                assert_eq!(client.snapshot().selected_host.as_deref(), Some("host-a"));
                assert_eq!(
                    client.snapshot().selected_session.as_deref(),
                    Some(expected.as_str()),
                    "in-memory snapshot must keep {expected}"
                );
                let disk_book: sessions::SessionBook = Store::open(&dir_path)
                    .unwrap()
                    .read_document("sessions")
                    .unwrap()
                    .expect("sessions document must exist on disk");
                assert_eq!(
                    disk_book
                        .selected
                        .get("host-a")
                        .cloned()
                        .flatten()
                        .as_deref(),
                    Some(expected.as_str()),
                    "on-disk SessionBook.selected must keep {expected}"
                );
                let reopened = ClientCore::with_auth(
                    secrets,
                    Arc::new(NoopObserver),
                    AuthRegistry::loopback_for_test(),
                );
                reopened
                    .initialize(
                        dir_path,
                        "archive-test-device".into(),
                        LegacyImport {
                            source: "toctou-cold-restart".into(),
                            host: None,
                            trusted_keys: Vec::new(),
                        },
                    )
                    .await
                    .unwrap();
                assert_eq!(reopened.snapshot().selected_host.as_deref(), Some("host-a"));
                assert_eq!(
                    reopened.snapshot().selected_session.as_deref(),
                    Some(expected.as_str()),
                    "cold-restarted ClientCore must restore {expected}"
                );
            }
        };

        // -------------------------------------------------------------------------
        // Case 1: Exact 4-step Round 3 TOCTOU race (`sync_sessions` external archive):
        //   1. `open_workspace_session("host-a", "B")` bumps generation to G and pauses
        //      right before committing B;
        //   2. `sync_sessions` (receiving catalog where A was externally archived) observes
        //      generation == G while selection is STILL A, computes successor C, and pauses
        //      right before `commit_selection_if_premise`;
        //   3. `open_workspace_session("host-a", "B")` resumes, commits B (bumping
        //      `selection_commit_seq` under the SAME generation G), and flushes to disk;
        //   4. `sync_sessions` resumes -> MUST reject stale premise `(G, S, Some(A))`,
        //      update sidebar row `A.archived = true`, and keep B in memory, disk & cold restart!
        // -------------------------------------------------------------------------
        client
            .open_workspace_session("host-a".into(), "A".into())
            .await
            .unwrap();
        let gen_before = client.base.selection_generation.load(Ordering::SeqCst);

        let open_entered = Arc::new(Notify::new());
        let open_release = Arc::new(Notify::new());
        *lock(&rt_a.open_before_commit_hook) = Some((open_entered.clone(), open_release.clone()));
        let open_client = client.clone();
        let open_task = tokio::spawn(async move {
            open_client
                .open_workspace_session("host-a".into(), "B".into())
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), open_entered.notified())
            .await
            .expect("open_workspace_session(B) did not pause before commit");

        let gen_during = client.base.selection_generation.load(Ordering::SeqCst);
        assert_eq!(gen_during, gen_before + 1);
        assert_eq!(
            rt_a.selected(),
            Some(ConversationKey::new("host-a", "A")),
            "B has bumped generation G but has not committed selection yet"
        );

        // Mark A archived on server so sync_sessions sees external archive of A -> successor C.
        {
            let mut cat = lock(&host_a.peer.catalog);
            cat["revision"] = serde_json::json!(2);
            for row in cat["sessions"].as_array_mut().unwrap() {
                if row["id"].as_str() == Some("A") {
                    row["archived"] = serde_json::json!(true);
                }
            }
        }
        let sync_entered = Arc::new(Notify::new());
        let sync_release = Arc::new(Notify::new());
        *lock(&rt_a.sync_after_premise_hook) = Some((sync_entered.clone(), sync_release.clone()));
        let rt_a_sync = rt_a.clone();
        let conn_a = rt_a.connection().unwrap();
        let sync_gen = rt_a.generation.load(Ordering::SeqCst);
        let sync_task = tokio::spawn(async move {
            let mut cache = kite_agent::sessions::CatalogCache::default();
            rt_a_sync
                .sync_sessions(&conn_a, &[], sync_gen, &mut cache)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), sync_entered.notified())
            .await
            .expect("sync_sessions did not reach commit_selection_if_premise");

        // Step 3: Release B to commit and flush under the SAME generation G.
        open_release.notify_one();
        open_task.await.unwrap().unwrap();
        assert_eq!(
            client.base.selection_generation.load(Ordering::SeqCst),
            gen_during,
            "B committed under the exact same generation G"
        );

        // Step 4: Release sync_sessions -> premise `(G, S, Some(A))` is invalidated by commit_seq!
        sync_release.notify_one();
        sync_task.await.unwrap().unwrap();
        assert!(
            rt_a.session_record("host-a", "A").unwrap().archived,
            "external archive of A must still be applied to catalog rows"
        );
        assert_memory_disk_and_cold_restart("B").await;

        // -------------------------------------------------------------------------
        // Case 2: Ordinary `sync_sessions` fallback (non-archive, starting from selected=None)
        // racing with `open_workspace_session("host-a", "B")` under the SAME generation G.
        // -------------------------------------------------------------------------
        rt_a.commit_selection_unconditional(
            None,
            Some(live::SelectedPersistence {
                host: "host-a".into(),
                session_id: None,
            }),
            |_| {},
        );
        let open_entered2 = Arc::new(Notify::new());
        let open_release2 = Arc::new(Notify::new());
        *lock(&rt_a.open_before_commit_hook) = Some((open_entered2.clone(), open_release2.clone()));
        let open_client2 = client.clone();
        let open_task2 = tokio::spawn(async move {
            open_client2
                .open_workspace_session("host-a".into(), "B".into())
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), open_entered2.notified())
            .await
            .expect("second open_workspace_session(B) did not pause before commit");

        let sync_entered2 = Arc::new(Notify::new());
        let sync_release2 = Arc::new(Notify::new());
        *lock(&rt_a.sync_after_premise_hook) = Some((sync_entered2.clone(), sync_release2.clone()));
        let rt_a_sync2 = rt_a.clone();
        let conn_a2 = rt_a.connection().unwrap();
        let sync_task2 = tokio::spawn(async move {
            let mut cache = kite_agent::sessions::CatalogCache::default();
            rt_a_sync2
                .sync_sessions(&conn_a2, &[], sync_gen, &mut cache)
                .await
        });
        tokio::time::timeout(Duration::from_secs(2), sync_entered2.notified())
            .await
            .expect("ordinary sync_sessions fallback did not pause before commit");

        open_release2.notify_one();
        open_task2.await.unwrap().unwrap();
        sync_release2.notify_one();
        sync_task2.await.unwrap().unwrap();
        assert_memory_disk_and_cold_restart("B").await;

        // -------------------------------------------------------------------------
        // Case 3: `preferred_conversation_with_premise` + `commit_selection_if_premise`
        // rejects stale same-generation premise after `open_session_for_generation(B, G)` commits.
        // -------------------------------------------------------------------------
        client
            .open_workspace_session("host-a".into(), "C".into())
            .await
            .unwrap();
        let shared_g = client.base.bump_selection_generation();
        let (pref_premise, preferred) = rt_a.preferred_conversation_with_premise("host-a", &[]);
        assert_eq!(pref_premise.intent_gen, shared_g);
        assert_eq!(preferred, Some(ConversationKey::new("host-a", "C")));
        // Commit B under the SAME generation `shared_g`.
        rt_a.open_session_for_generation("B".into(), shared_g)
            .await
            .unwrap();
        let pref_commit =
            rt_a.commit_selection_if_premise(&pref_premise, preferred, None, |_, _| {});
        assert!(
            !pref_commit.applied,
            "preferred_conversation commit must reject stale same-generation premise"
        );
        assert_memory_disk_and_cold_restart("B").await;

        // -------------------------------------------------------------------------
        // Case 4: `AdvanceBackgroundLocal { premise }` and `apply_session_deletion`
        // same-generation premise invalidation never clobbers B.
        // -------------------------------------------------------------------------
        client
            .open_workspace_session("host-a".into(), "C".into())
            .await
            .unwrap();
        let shared_g2 = client.base.bump_selection_generation();
        let stale_bg_premise = rt_a.selection_premise();
        assert_eq!(stale_bg_premise.intent_gen, shared_g2);
        rt_a.open_session_for_generation("B".into(), shared_g2)
            .await
            .unwrap();
        // Archiving C as AdvanceBackgroundLocal with stale premise `(shared_g2, S, Some(C))`
        // must NOT overwrite B even though generation is still `shared_g2`.
        let plan = rt_a
            .begin_optimistic_archive(
                "C".into(),
                true,
                sessions::OptimisticSelectionAction::AdvanceBackgroundLocal {
                    premise: stale_bg_premise,
                },
            )
            .await
            .unwrap();
        assert_eq!(
            rt_a.selected(),
            Some(ConversationKey::new("host-a", "B")),
            "AdvanceBackgroundLocal must not clobber same-generation commit B"
        );
        let post_gen = plan.post_selection_gen;
        rt_a.finish_optimistic_archive(plan, "C".into(), true, post_gen)
            .await
            .unwrap();
        assert_memory_disk_and_cold_restart("B").await;

        // Deleting C via `apply_session_deletion_with_premise` with a stale same-generation
        // premise `(shared_g3, S, Some(C))` after B committed under `shared_g3` must still
        // remove C from catalog/UI without overwriting B in memory, disk, or cold restart!
        client
            .open_workspace_session("host-a".into(), "C".into())
            .await
            .unwrap();
        let shared_g3 = client.base.bump_selection_generation();
        let stale_del_premise = rt_a.selection_premise();
        assert_eq!(stale_del_premise.intent_gen, shared_g3);
        assert_eq!(
            stale_del_premise.selected,
            Some(ConversationKey::new("host-a", "C"))
        );
        let before_del = rt_a.snapshot();
        rt_a.open_session_for_generation("B".into(), shared_g3)
            .await
            .unwrap();
        let mut a_archived = a.clone();
        a_archived.archived = true;
        let del_catalog = kite_agent::sessions::Catalog {
            revision: 10,
            now_ms: 10_000,
            sessions: vec![a_archived, b.clone()],
        };
        rt_a.apply_session_deletion_with_premise(
            "host-a",
            "C",
            &del_catalog,
            &before_del,
            Vec::new(),
            stale_del_premise,
        )
        .unwrap();
        assert!(
            rt_a.session_record("host-a", "C").is_none(),
            "deleted session C must still be removed from catalog"
        );
        assert_memory_disk_and_cold_restart("B").await;

        client.disconnect_all().await.unwrap();
        host_a.stop();
        host_b.stop();
    }
}
