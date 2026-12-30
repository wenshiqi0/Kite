use super::*;
use kite_agent::sessions::{Catalog, OpenedSession, Record, Repository};
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct SessionCleanup {
    pub reclaimed: u32,
    pub retained: u32,
    pub failed: u32,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(super) struct CachedConversation {
    pub(super) messages: SharedItems,
    pub(super) available: bool,
    viewed_ms: i64,
}
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(super) struct SessionBook {
    pub(super) catalogs: BTreeMap<String, Vec<Record>>,
    selected: BTreeMap<String, Option<String>>,
    revisions: BTreeMap<String, u64>,
    #[serde(default)]
    pub(super) machines: BTreeMap<String, String>,
    #[serde(default)]
    sorts: BTreeMap<String, SessionSort>,
    #[serde(default)]
    git_workspaces: BTreeMap<String, BTreeMap<String, kite_agent::sessions::GitWorkspace>>,
    #[serde(default, skip_serializing)]
    pub(super) histories: BTreeMap<String, CachedConversation>,
}
impl SessionBook {
    pub(super) fn is_archived_only(&self, host: &str, session_id: &str) -> bool {
        let Some(records) = self.catalogs.get(host) else {
            return false;
        };
        let Some(record) = records.iter().find(|r| r.id == session_id) else {
            return false;
        };
        record.archived
            && !records.iter().any(|other| {
                other.id != record.id
                    && !other.archived
                    && (record
                        .reference
                        .as_ref()
                        .zip(other.reference.as_ref())
                        .is_some_and(|(a, b)| a == b)
                        || (!record.pane_id.is_empty() && record.pane_id == other.pane_id))
            })
    }
}
fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}
pub(super) fn views(
    records: &[Record],
    agents: &[Agent],
    sort: SessionSort,
) -> Vec<ConversationSession> {
    views_with_git(records, agents, sort, None)
}
pub(super) fn views_with_git(
    records: &[Record],
    agents: &[Agent],
    sort: SessionSort,
    git_workspaces: Option<&BTreeMap<String, kite_agent::sessions::GitWorkspace>>,
) -> Vec<ConversationSession> {
    let mut result: Vec<_> = records
        .iter()
        .map(|r| {
            let live = agents.iter().find(|a| r.matches(a));
            ConversationSession {
                id: r.id.clone(),
                provider: r.provider.clone(),
                title: r.title.clone(),
                preview: r.preview.clone(),
                cwd: r.cwd.clone(),
                archived: r.archived,
                updated_ms: r.updated_ms,
                created_ms: r.created_ms,
                agent_id: live.map(|a| a.terminal_id.clone()),
                status: live
                    .map(|a| {
                        if a.launch_pending {
                            "starting".into()
                        } else {
                            a.agent_status.clone()
                        }
                    })
                    .unwrap_or_else(|| "saved".into()),
                recorded: r.reference.is_some(),
                subagents: live
                    .and_then(|a| {
                        a.subagents
                            .as_ref()
                            .map(|children| children.iter().cloned().map(Into::into).collect())
                    })
                    .unwrap_or_else(|| {
                        r.subagents
                            .iter()
                            .cloned()
                            .map(|mut child| {
                                if matches!(
                                    child.status.as_str(),
                                    "working" | "blocked" | "question" | "starting"
                                ) {
                                    child.status = "unknown".into();
                                }
                                child
                            })
                            .collect()
                    }),
                subagents_error: live.is_some_and(|a| a.subagents_error),
                associated_tasks: Vec::new(),
                delegation: r.delegation.clone(),
                delegated_child: r.is_delegated_child(),
                git_workspace: r
                    .git_workspace
                    .clone()
                    .or_else(|| git_workspaces.and_then(|map| map.get(&r.id).cloned())),
                handoff: r.handoff.clone(),
                workflow_summary: None,
                unread_count: 0,
            }
        })
        .collect();
    sort_views(&mut result, sort);
    result
}

fn sort_views(result: &mut [ConversationSession], sort: SessionSort) {
    result.sort_by(|a, b| compare_sessions(a, b, sort));
}

fn compare_sessions(
    a: &ConversationSession,
    b: &ConversationSession,
    sort: SessionSort,
) -> std::cmp::Ordering {
    (match sort {
        SessionSort::Newest => b.created_ms.cmp(&a.created_ms),
        SessionSort::Oldest => a.created_ms.cmp(&b.created_ms),
        SessionSort::RecentActivity => b.updated_ms.cmp(&a.updated_ms),
        SessionSort::Title => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
    })
    .then_with(|| b.created_ms.cmp(&a.created_ms))
    .then_with(|| a.id.cmp(&b.id))
}

pub(super) fn workspace_order(
    workspaces: &[HostConnection],
    sort: SessionSort,
) -> Vec<ConversationKey> {
    let mut rows: Vec<_> = workspaces
        .iter()
        .flat_map(|workspace| {
            workspace
                .sessions
                .iter()
                .map(|session| (&workspace.host_id, session))
        })
        .collect();
    rows.sort_by(|(host_a, a), (host_b, b)| {
        compare_sessions(a, b, sort).then_with(|| host_a.cmp(host_b))
    });
    rows.into_iter()
        .map(|(host, session)| ConversationKey::new(host, &session.id))
        .collect()
}

/// Use the order the user acted on, before the remote mutation changes metadata.
fn next_session(
    previous: &[ConversationSession],
    removed: &str,
    records: &[Record],
    sort: SessionSort,
) -> Option<String> {
    let available = |id: &str| {
        records
            .iter()
            .any(|r| r.id == id && !r.archived && !r.is_delegated_child() && r.id != removed)
    };
    if let Some(at) = previous.iter().position(|s| s.id == removed)
        && let Some(next) = previous[at + 1..]
            .iter()
            .chain(previous[..at].iter().rev())
            .find(|s| available(&s.id))
    {
        return Some(next.id.clone());
    }
    views(records, &[], sort)
        .into_iter()
        .find(|s| available(&s.id))
        .map(|s| s.id)
}

pub(super) fn saved_record<'a>(key: &ConversationKey, book: &'a SessionBook) -> Option<&'a Record> {
    book.catalogs
        .get(&key.host)?
        .iter()
        .find(|r| r.id == key.conversation)
}

pub(super) fn record_for_agent<'a>(
    host: &str,
    book: &'a SessionBook,
    agent: &Agent,
) -> Option<&'a Record> {
    book.catalogs
        .get(host)?
        .iter()
        .find(|record| record.matches(agent))
}

/// The pane serving a conversation. An archived record keeps its running agent out of
/// the chat. `launching` is the pane opened for this conversation: a saved thread cannot
/// match it until it reports that thread, and no other session-less pane may stand in.
pub(super) fn conversation_agent<'a>(
    key: &ConversationKey,
    book: &SessionBook,
    agents: &'a [Agent],
    launching: Option<&str>,
) -> Option<&'a Agent> {
    match saved_record(key, book) {
        Some(record) if record.archived => None,
        Some(record) => agents.iter().find(|a| record.matches(a)).or_else(|| {
            let terminal = launching?;
            agents
                .iter()
                .find(|a| a.terminal_id == terminal && a.agent_session.is_none())
        }),
        None => agents.iter().find(|a| a.terminal_id == key.conversation),
    }
}

fn activity_status<'a>(
    agent: &'a Agent,
    paused: bool,
    question: bool,
    runtime: Option<&kite_agent::interaction::RuntimeState>,
) -> &'a str {
    if agent.launch_pending {
        "starting"
    } else if paused {
        "paused"
    } else if question {
        "question"
    } else if runtime
        .is_some_and(|r| r.approval().is_some() || r.phase() == ResponseActivity::Waiting)
    {
        "blocked"
    } else if runtime.is_some_and(|r| r.phase() == ResponseActivity::Failed) {
        "failed"
    } else if runtime.is_some_and(|r| {
        matches!(
            r.phase(),
            ResponseActivity::Sending
                | ResponseActivity::Thinking
                | ResponseActivity::Tool
                | ResponseActivity::Responding
        )
    }) {
        "working"
    } else {
        agent.agent_status.as_str()
    }
}

impl SessionBook {
    pub(super) fn delegated_child(&self, host: &str, id: &str) -> bool {
        self.catalogs
            .get(host)
            .is_some_and(|rows| rows.iter().any(|r| r.id == id && r.is_delegated_child()))
    }

    /// Listable domain `L` (Spec §2.1 U1): present in cached catalog, unarchived, non-child.
    pub(super) fn is_active_listable(&self, host: &str, id: &str) -> bool {
        self.catalogs.get(host).is_some_and(|rows| {
            rows.iter()
                .any(|r| r.id == id && !r.archived && !r.is_delegated_child())
        })
    }

    pub(super) fn listable_unread_total(
        &self,
        saved_hosts: &BTreeSet<String>,
        inbox: &notifications::NotificationInbox,
    ) -> u32 {
        let unread_by_session = inbox.unread_counts_by_session();
        self.listable_unread_total_from_map(saved_hosts, &unread_by_session)
    }

    pub(super) fn listable_unread_total_from_map(
        &self,
        saved_hosts: &BTreeSet<String>,
        unread_by_session: &BTreeMap<(String, String), u32>,
    ) -> u32 {
        let mut total = 0u32;
        for host in saved_hosts {
            if let Some(records) = self.catalogs.get(host) {
                for record in records {
                    if !record.archived
                        && !record.is_delegated_child()
                        && let Some(&count) =
                            unread_by_session.get(&(host.clone(), record.id.clone()))
                    {
                        total = total.saturating_add(count);
                    }
                }
            }
        }
        total
    }
}

impl AppCore {
    pub async fn set_session_sort(self: &Arc<Self>, sort: SessionSort) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let host = core
                .snapshot()
                .selected_host
                .ok_or_else(|| AppError::State("host unavailable".into()))?;
            lock(&core.session_book).sorts.insert(host.clone(), sort);
            core.persist_session_book()?;
            core.update(|s| {
                s.session_sort = sort;
                sort_views(&mut s.sessions, sort);
            });
            Ok(())
        })
        .await
    }

    #[cfg(test)]
    pub(super) async fn refresh_session_activity(&self, c: &Connected, generation: u64) {
        // One batch covers questions in every session, including archived running
        // sessions and sessions which this phone has never opened.
        let command = composer::helper_command(&format!(
            "session-facts --terminal-path {} --compressed",
            composer::quote(c.terminal_path_arg())
        ));
        let facts = match tokio::time::timeout(
            Duration::from_secs(15),
            composer::read_compressed_json(&c.ssh, &command, 4 * 1024 * 1024),
        )
        .await
        {
            Ok(Ok(output)) => serde_json::from_slice(&output).ok(),
            _ => None,
        };
        self.apply_session_activity(c, generation, facts.as_ref())
            .await;
    }

    pub(super) async fn apply_session_activity(
        &self,
        c: &Connected,
        generation: u64,
        observed: Option<&serde_json::Value>,
    ) {
        #[derive(Deserialize)]
        struct Facts {
            facts: Vec<Fact>,
        }
        #[derive(Deserialize)]
        struct Fact {
            session_id: String,
            thread: String,
            controls: String,
            controls_known: bool,
            interaction: Option<kite_agent::notifications::Interaction>,
            #[serde(default)]
            git_workspace: Option<kite_agent::sessions::GitWorkspace>,
        }
        if self.generation.load(Ordering::SeqCst) != generation {
            return;
        }
        let facts = observed.and_then(|value| Facts::deserialize(value).ok());
        let snapshot = self.snapshot();
        let mut clients = self.chat_clients.lock().await;
        let mut retired = self.prune_closed_chat_clients(&mut clients);
        let mut states = BTreeMap::new();
        let mut details = BTreeMap::new();
        let mut git_updates = BTreeMap::new();
        let mut routed = Vec::new();
        let observed_at = now_ms();
        for session in &snapshot.sessions {
            let fact = facts
                .as_ref()
                .and_then(|facts| facts.facts.iter().find(|f| f.session_id == session.id));
            if let Some(fact) = fact {
                let sanitized = fact
                    .git_workspace
                    .clone()
                    .and_then(worktrees::sanitize_git_workspace);
                git_updates.insert(session.id.clone(), sanitized);
            }
            let agent = session
                .agent_id
                .as_ref()
                .and_then(|id| snapshot.agents.iter().find(|a| &a.terminal_id == id));
            let Some(agent) = agent else { continue };
            let controls = fact
                .filter(|f| f.controls_known)
                .map(|f| kite_agent::async_input::history(&f.thread, f.controls.as_bytes()));
            let client = clients
                .get(&AgentKey::new(&c.host.id, agent))
                .filter(|c| !c.is_closed());
            if let (Some(client), Some(controls)) = (client, &controls) {
                client.reconcile_async(controls);
            }
            let runtime = client.map(|c| c.runtime());
            let runtime_question = runtime.as_ref().and_then(|r| r.question());
            let runtime_approval = runtime.as_ref().and_then(|r| r.approval());
            let question = runtime_question.is_some()
                || controls.as_ref().is_some_and(|h| !h.pending.is_empty());
            let paused = lock(&self.paused_processes)
                .contains_key(&pane_key(&c.host.id, &agent.terminal_id));
            let fact_interaction = fact.and_then(|fact| fact.interaction.as_ref());
            let status = match fact_interaction.map(|interaction| interaction.kind) {
                Some(kite_agent::notifications::InteractionKind::Approval) => "blocked",
                Some(kite_agent::notifications::InteractionKind::Question) => "question",
                None => activity_status(agent, paused, question, runtime.as_ref()),
            };
            states.insert(session.id.clone(), status.to_owned());
            if !session.archived && !session.delegated_child {
                match status {
                    "question" => {
                        let (summary, detail_key) = if let Some(q) = runtime_question.as_ref() {
                            (live::question_summary(q), format!("q:{}", q.id))
                        } else if let Some(interaction) = fact_interaction.filter(|i| {
                            i.kind == kite_agent::notifications::InteractionKind::Question
                        }) {
                            (
                                interaction
                                    .question
                                    .as_deref()
                                    .map(live::sanitize_summary)
                                    .unwrap_or_default(),
                                format!("fi:{}", interaction.id),
                            )
                        } else if let Some(pending) =
                            controls.as_ref().and_then(|h| h.pending.first())
                        {
                            (
                                live::question_summary(&pending.prompt),
                                format!("async:{}", pending.prompt.id),
                            )
                        } else {
                            (String::new(), "status:question".into())
                        };
                        details.insert(
                            session.id.clone(),
                            live::PendingActionDetail {
                                kind: InboxPendingActionKind::Question,
                                summary,
                                key: detail_key,
                                observed_ms: observed_at,
                            },
                        );
                    }
                    "blocked" => {
                        let (summary, detail_key) = if let Some(a) = runtime_approval.as_ref() {
                            (live::approval_summary(a), format!("a:{}", a.id))
                        } else if let Some(interaction) = fact_interaction.filter(|i| {
                            i.kind == kite_agent::notifications::InteractionKind::Approval
                        }) {
                            let text = interaction
                                .command
                                .as_deref()
                                .or(interaction.cwd.as_deref())
                                .map(live::sanitize_summary)
                                .unwrap_or_default();
                            (text, format!("fi:{}", interaction.id))
                        } else {
                            (String::new(), "status:blocked".into())
                        };
                        details.insert(
                            session.id.clone(),
                            live::PendingActionDetail {
                                kind: InboxPendingActionKind::Approval,
                                summary,
                                key: detail_key,
                                observed_ms: observed_at,
                            },
                        );
                    }
                    _ => {}
                }
            }
            if let Some(runtime) = runtime.filter(|_| !session.archived) {
                routed.push((ConversationKey::new(&c.host.id, &session.id), runtime));
            }
        }
        let in_flight = self.in_flight_chat_connects(generation);
        retired.extend(self.evict_idle_chat_clients(
            &mut clients,
            MAX_CHAT_CLIENTS,
            in_flight,
            None,
        ));
        drop(clients);
        drop(retired);
        if self.generation.load(Ordering::SeqCst) == generation {
            if !git_updates.is_empty() {
                let mut git_changed = false;
                {
                    let mut book = lock(&self.session_book);
                    let entry = book.git_workspaces.entry(c.host.id.clone()).or_default();
                    for (session_id, workspace) in &git_updates {
                        match workspace {
                            Some(workspace) => {
                                if entry.get(session_id) != Some(workspace) {
                                    entry.insert(session_id.clone(), workspace.clone());
                                    git_changed = true;
                                }
                            }
                            None => {
                                if entry.remove(session_id).is_some() {
                                    git_changed = true;
                                }
                            }
                        }
                    }
                }
                if git_changed && let Err(error) = self.persist_session_book() {
                    log::debug!("git workspace cache persistence unavailable: {error}");
                }
            }
            self.route_runtime(routed);
            let mut state = lock(&self.state);
            let mut next_details = BTreeMap::new();
            for (session_id, mut detail) in details {
                if let Some(existing) = state.pending_details.get(&session_id)
                    && existing.kind == detail.kind
                    && existing.key == detail.key
                {
                    detail.observed_ms = existing.observed_ms;
                }
                next_details.insert(session_id, detail);
            }
            let mut changed = state.pending_details != next_details;
            state.pending_details = next_details;
            for session in &mut state.snapshot.sessions {
                if let Some(status) = states.remove(&session.id)
                    && session.status != status
                {
                    session.status = status;
                    changed = true;
                }
                if let Some(workspace) = git_updates.remove(&session.id)
                    && session.git_workspace != workspace
                {
                    session.git_workspace = workspace;
                    changed = true;
                }
            }
            if changed {
                self.publish(state);
            }
        }
    }

    /// A notification changes nothing on its own, but its conversation may now hold
    /// a request: read it through that conversation's client, whichever is on screen.
    pub(super) async fn route_notice(&self, c: &Connected, key: &ConversationKey) {
        let snapshot = self.snapshot();
        let client = {
            let book = lock(&self.session_book);
            conversation_agent(key, &book, &snapshot.agents, None)
                .map(|a| AgentKey::new(&key.host, a))
        };
        let Some(client) = client else {
            return;
        };
        if key.host != c.host.id {
            return;
        }
        let (runtime, retired) = {
            let mut clients = self.chat_clients.lock().await;
            let retired = self.prune_closed_chat_clients(&mut clients);
            let runtime = clients.get(&client).map(|client| client.runtime());
            (runtime, retired)
        };
        drop(retired);
        if let Some(runtime) = runtime {
            self.route_runtime(vec![(key.clone(), runtime)]);
        }
    }

    pub(super) fn cached_history(
        &self,
        conversation: &ConversationKey,
    ) -> Option<CachedConversation> {
        let key = conversation.cache_key();
        if let Some(value) = lock(&self.session_book).histories.get(&key).cloned() {
            return Some(value);
        }
        let value = {
            lock(&self.store)
                .as_ref()?
                .read_document::<CachedConversation>(&conversation.cache_document())
        };
        match value {
            Ok(Some(value)) => {
                lock(&self.session_book)
                    .histories
                    .insert(key.clone(), value.clone());
                if let Err(error) = self.trim_memory_history(&key) {
                    self.report(&error);
                }
                Some(value)
            }
            Ok(None) => None,
            Err(error) => {
                self.report(&error.into());
                None
            }
        }
    }
    fn trim_memory_history(&self, keep: &str) -> Result<(), AppError> {
        if lock(&self.session_book).histories.len() <= 4 {
            return Ok(());
        }
        self.flush_history_caches(true)?;
        let mut book = lock(&self.session_book);
        while book.histories.len() > 4 {
            let oldest = book
                .histories
                .iter()
                .filter(|(key, _)| key.as_str() != keep)
                .min_by_key(|(_, v)| v.viewed_ms)
                .map(|(key, _)| key.clone());
            if let Some(key) = oldest {
                book.histories.remove(&key);
            } else {
                break;
            }
        }
        Ok(())
    }
    pub(super) fn flush_history_caches(&self, force: bool) -> Result<(), AppError> {
        let keys: Vec<_> = lock(&self.dirty_histories).iter().cloned().collect();
        for key in keys {
            if !force
                && lock(&self.history_cache_written)
                    .get(&key)
                    .is_some_and(|t| t.elapsed() < Duration::from_secs(2))
            {
                continue;
            }
            let book = lock(&self.session_book);
            let cache = book.histories.get(&key).cloned();
            if let Some(cache) = cache {
                if let Some(store) = lock(&self.store).as_ref() {
                    store.write_document(&ConversationKey::cache_document_of(&key), &cache)?;
                }
                lock(&self.history_cache_written).insert(key.clone(), Instant::now());
                if book.histories.get(&key).is_some_and(|current| {
                    Arc::ptr_eq(&current.messages, &cache.messages)
                        && current.available == cache.available
                }) {
                    lock(&self.dirty_histories).remove(&key);
                }
            }
        }
        Ok(())
    }
    fn persist_session_book(&self) -> Result<(), AppError> {
        let book = lock(&self.session_book);
        if let Some(store) = lock(&self.store).as_ref() {
            store.write_document("sessions", &*book)?;
        }
        Ok(())
    }
    pub(super) fn remember_machine(&self, host: &str, machine: Option<&str>) {
        if let Some(machine) = machine {
            lock(&self.session_book)
                .machines
                .insert(host.into(), machine.into());
            if let Err(error) = self.persist_session_book() {
                log::debug!("machine identity cache unavailable: {error}");
            }
        }
    }
    pub(super) fn restore_session_cache(&self) {
        let Some(host) = self.snapshot().selected_host else {
            return;
        };
        let book = lock(&self.session_book).clone();
        let records = book.catalogs.get(&host).cloned().unwrap_or_default();
        let selected = book
            .selected
            .get(&host)
            .cloned()
            .flatten()
            .filter(|id| records.iter().any(|r| &r.id == id));
        let selected = selected.map(|id| ConversationKey::new(&host, id));
        self.select(selected, |s| {
            s.machine = book.machines.get(&host).cloned();
            s.session_sort = book.sorts.get(&host).copied().unwrap_or(s.session_sort);
            s.sessions = views_with_git(
                &records,
                &s.agents,
                s.session_sort,
                book.git_workspaces.get(&host),
            );
        });
    }
    pub(super) fn install_catalog(
        &self,
        host: &str,
        catalog: &Catalog,
    ) -> Result<Catalog, AppError> {
        // Prepare any persisted destination cache before publishing a newly known
        // identity. Reconciliation must not read whole transcripts under its lock.
        let snapshot = self.snapshot();
        if snapshot.selected_host.as_deref() == Some(host) {
            for record in &catalog.sessions {
                let Some(agent) = snapshot.agents.iter().find(|agent| record.matches(agent)) else {
                    continue;
                };
                let pane = ConversationKey::new(host, &agent.terminal_id);
                if self.read_live(&pane, |_| ()).is_some() {
                    let key = ConversationKey::new(host, &record.id);
                    if let Some(seed) = self.live_seed(&key) {
                        // Protected runtimes may exceed four; retain each seed in
                        // the destination object before the cache LRU trims it.
                        lock(&self.state).live.open(&key, Some(seed));
                    }
                }
            }
        }
        let mut book = lock(&self.session_book);
        if book
            .revisions
            .get(host)
            .is_some_and(|revision| *revision > catalog.revision)
        {
            return Ok(Catalog {
                revision: *book.revisions.get(host).unwrap_or(&0),
                now_ms: catalog.now_ms,
                sessions: book.catalogs.get(host).cloned().unwrap_or_default(),
            });
        }
        let changed = book.catalogs.get(host) != Some(&catalog.sessions)
            || book.revisions.get(host) != Some(&catalog.revision);
        let removed_ids: Vec<_> = book
            .catalogs
            .get(host)
            .into_iter()
            .flatten()
            .filter(|record| !catalog.sessions.iter().any(|r| r.id == record.id))
            .map(|record| record.id.clone())
            .collect();
        let removed: Vec<_> = removed_ids
            .iter()
            .map(|id| ConversationKey::new(host, id).cache_key())
            .collect();
        if let Some(workspaces) = book.git_workspaces.get_mut(host) {
            for id in &removed_ids {
                workspaces.remove(id);
            }
        }
        // Keep the book lease through removal so a stale history writer cannot recreate the file.
        for key in removed {
            book.histories.remove(&key);
            lock(&self.dirty_histories).remove(&key);
            lock(&self.history_cache_written).remove(&key);
            if let Some(store) = lock(&self.store).as_ref() {
                store.remove_document(&ConversationKey::cache_document_of(&key))?;
            }
        }
        if changed {
            book.catalogs.insert(host.into(), catalog.sessions.clone());
            book.revisions.insert(host.into(), catalog.revision);
        }
        drop(book);
        if changed {
            self.persist_session_book()?;
        }
        // Reconcile notices on every catalog install: clears removed/newly-archived/child
        // sessions and brings cold push notices into the listable unread total (U1/§2.2).
        self.reconcile_notices()?;
        Ok(catalog.clone())
    }
    pub(super) fn session_record(&self, host: &str, id: &str) -> Option<Record> {
        lock(&self.session_book)
            .catalogs
            .get(host)?
            .iter()
            .find(|r| r.id == id)
            .cloned()
    }
    /// The conversation to show once `agents` are known.
    pub(super) fn preferred_conversation(
        &self,
        host: &str,
        agents: &[Agent],
    ) -> Option<ConversationKey> {
        let snapshot = self.snapshot();
        let book = lock(&self.session_book);
        let records = book
            .catalogs
            .get(host)
            .map(Vec::as_slice)
            .unwrap_or_default();
        let selected = snapshot
            .selected_session
            .as_ref()
            .or_else(|| book.selected.get(host).and_then(Option::as_ref));
        if let Some(record) = selected.and_then(|id| records.iter().find(|r| &r.id == id)) {
            return Some(ConversationKey::new(host, &record.id));
        }
        let agent = agents.iter().find(|a| {
            !records
                .iter()
                .any(|r| (r.archived || r.is_delegated_child()) && r.matches(a))
        })?;
        let id = records
            .iter()
            .find(|r| r.matches(agent))
            .map_or(&agent.terminal_id, |r| &r.id);
        Some(ConversationKey::new(host, id))
    }
    /// The conversation an agent's events belong to: its catalog record, unless the
    /// pane's own session is the one still running because that record is too new.
    pub(super) fn agent_conversation(&self, host: &str, agent: &Agent) -> ConversationKey {
        let saved = lock(&self.session_book)
            .catalogs
            .get(host)
            .and_then(|records| records.iter().find(|r| r.matches(agent)))
            .map(|r| ConversationKey::new(host, &r.id));
        let state = lock(&self.state);
        match saved {
            Some(key) if state.live.get(&key).is_some() => key,
            saved => state
                .live
                .bound_to(host, &agent.terminal_id)
                .or(saved)
                .unwrap_or_else(|| ConversationKey::new(host, &agent.terminal_id)),
        }
    }
    fn update_session_rows(&self, snapshot: &mut Snapshot, c: &Connected, generation: u64) {
        if self.generation.load(Ordering::SeqCst) != generation
            || snapshot.selected_host.as_deref() != Some(c.host.id.as_str())
        {
            return;
        }
        // An operation may have installed a newer catalogue while this poll was running.
        let book = lock(&self.session_book);
        let Some(records) = book.catalogs.get(&c.host.id) else {
            return;
        };
        let mut rows = views_with_git(
            records,
            &snapshot.agents,
            snapshot.session_sort,
            book.git_workspaces.get(&c.host.id),
        );
        for row in &mut rows {
            if let Some(previous) = snapshot
                .sessions
                .iter()
                .find(|s| s.id == row.id && s.agent_id == row.agent_id)
                && matches!(previous.status.as_str(), "question" | "paused" | "failed")
            {
                // Retain refined state until this poll's batch reconciliation.
                row.status = previous.status.clone();
            }
        }
        snapshot.sessions = rows;
    }

    pub(super) async fn sync_sessions(
        &self,
        c: &Connected,
        agents: &[Agent],
        generation: u64,
        catalog_cache: &mut CatalogCache,
    ) -> Result<(), AppError> {
        let catalog = Repository::new(&c.ssh)
            .observe_cached(agents, catalog_cache)
            .await?;
        if self.generation.load(Ordering::SeqCst) != generation {
            return Ok(());
        }
        let catalog = self.install_catalog(&c.host.id, &catalog)?;
        if self.generation.load(Ordering::SeqCst) != generation {
            return Ok(());
        }
        let update_rows =
            |snapshot: &mut Snapshot| self.update_session_rows(snapshot, c, generation);
        let Ok(_selection_guard) = self.operations.try_lock() else {
            // The operation owns selection. The sidebar can still reflect the host catalogue.
            self.update(update_rows);
            return Ok(());
        };
        let current = self.snapshot();
        if self.generation.load(Ordering::SeqCst) != generation
            || current.selected_host.as_deref() != Some(c.host.id.as_str())
        {
            return Ok(());
        }
        let mut selected = current
            .selected_session
            .clone()
            .filter(|id| catalog.sessions.iter().any(|r| &r.id == id));
        if selected.is_none() {
            selected = current
                .selected_agent
                .as_ref()
                .and_then(|id| agents.iter().find(|a| &a.terminal_id == id))
                .and_then(|a| catalog.sessions.iter().find(|r| r.matches(a)))
                .map(|r| r.id.clone());
        }
        if selected.is_none() {
            selected = lock(&self.session_book)
                .selected
                .get(&c.host.id)
                .cloned()
                .flatten()
                .filter(|id| catalog.sessions.iter().any(|r| &r.id == id));
        }
        if selected.is_none() && current.selected_agent.is_none() {
            selected = views(&catalog.sessions, agents, current.session_sort)
                .into_iter()
                .find(|r| !r.archived && !r.delegated_child)
                .map(|r| r.id);
        }
        let next = selected
            .as_ref()
            .or(current
                .selected_agent
                .as_ref()
                .filter(|id| agents.iter().any(|a| &a.terminal_id == *id)))
            .map(|id| ConversationKey::new(&c.host.id, id));
        self.select(next, update_rows);
        let selected_changed = {
            let mut book = lock(&self.session_book);
            if book.selected.get(&c.host.id) != Some(&selected) {
                book.selected.insert(c.host.id.clone(), selected);
                true
            } else {
                false
            }
        };
        if selected_changed {
            self.persist_session_book()?;
        }
        Ok(())
    }
    pub(super) async fn prepare_session_agent(
        &self,
        c: &Connected,
        agents: &[Agent],
        catalog_cache: &mut CatalogCache,
    ) -> Result<Option<Agent>, AppError> {
        let catalog = Repository::new(&c.ssh)
            .observe_cached(agents, catalog_cache)
            .await?;
        let catalog = self.install_catalog(&c.host.id, &catalog)?;
        if agents.is_empty() && !catalog.sessions.is_empty() {
            let selected = lock(&self.session_book)
                .selected
                .get(&c.host.id)
                .cloned()
                .flatten();
            let ordered = views(&catalog.sessions, agents, self.snapshot().session_sort);
            let record = selected
                .as_ref()
                .and_then(|id| catalog.sessions.iter().find(|r| &r.id == id && !r.archived))
                .or_else(|| {
                    ordered
                        .iter()
                        .find(|r| !r.archived && !r.delegated_child)
                        .and_then(|view| catalog.sessions.iter().find(|r| r.id == view.id))
                });
            if let Some(record) = record.filter(|r| {
                r.provider == "codex"
                    && r.reference.is_some()
                    && self.snapshot().providers.iter().any(|p| p.id == r.provider)
            }) {
                return Ok(Some(
                    Repository::new(&c.ssh)
                        .resume(&record.id, c.terminal_path_arg())
                        .await?,
                ));
            }
        }
        Ok(None)
    }
    pub(super) fn cache_conversation(
        &self,
        conversation: &ConversationKey,
        messages: &SharedItems,
        available: bool,
    ) -> Result<bool, AppError> {
        let key = conversation.cache_key();
        let mut book = lock(&self.session_book);
        if book
            .catalogs
            .get(&conversation.host)
            .is_some_and(|records| !records.iter().any(|r| r.id == conversation.conversation))
        {
            return Ok(false);
        }
        if book.histories.get(&key).is_some_and(|v| {
            (Arc::ptr_eq(&v.messages, messages) || v.messages.as_ref() == messages.as_ref())
                && v.available == available
        }) {
            return Ok(false);
        }
        if messages.is_empty()
            && book
                .histories
                .get(&key)
                .is_some_and(|c| !c.messages.is_empty())
        {
            return Ok(false);
        }
        book.histories.insert(
            key.clone(),
            CachedConversation {
                messages: messages.clone(),
                available,
                viewed_ms: now_ms(),
            },
        );
        drop(book);
        lock(&self.dirty_histories).insert(key.clone());
        self.flush_history_caches(false)?;
        self.trim_memory_history(&key)?;
        Ok(true)
    }
    pub(super) async fn save_preview(
        &self,
        c: &Connected,
        id: &str,
        text: &str,
        first_user: bool,
    ) -> Result<(), AppError> {
        let repository = Repository::new(&c.ssh);
        if let Some((record, rev)) = repository.note_record(id, text, first_user).await?
            && self
                .install_opened_record(&c.host.id, &record, Some(rev), false)?
                .is_some()
        {
            // Immediately publish updated provisional title/preview without waiting
            // for a catalog-watch round trip (Issue 4).
            self.update(|s| self.update_session_rows(s, c, c.generation));
        }
        Ok(())
    }

    /// Manually rename a session (active or archived), locking `automatic_title = false` on the host.
    pub async fn rename_session(
        self: &Arc<Self>,
        id: String,
        title: String,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let cleaned = kite_agent::normalize_manual_title(&title);
            if cleaned.is_empty() {
                return Err(AppError::State("session title cannot be empty".into()));
            }
            let Some((record, rev)) = Repository::new(&c.ssh).rename(&id, &cleaned).await? else {
                return Err(AppError::State("session unavailable".into()));
            };
            let applied = {
                let mut book = lock(&core.session_book);
                // Only apply the rename receipt if its revision is not older than the cached
                // catalog revision so late receipts never clobber newer state (e.g. archive) (B-12).
                if book
                    .revisions
                    .get(&c.host.id)
                    .is_none_or(|existing| rev >= *existing)
                {
                    if let Some(sessions) = book.catalogs.get_mut(&c.host.id)
                        && let Some(existing) = sessions.iter_mut().find(|r| r.id == record.id)
                    {
                        *existing = record.clone();
                    }
                    book.revisions.insert(c.host.id.clone(), rev);
                    true
                } else {
                    false
                }
            };
            if applied {
                core.persist_session_book()?;
                c.invalidate_provider_scan();
                core.update(|s| core.update_session_rows(s, &c, c.generation));
            }
            Ok(())
        })
        .await
    }

    pub(super) async fn record_history(
        &self,
        c: &Connected,
        key: &ConversationKey,
    ) -> Result<(), AppError> {
        self.flush_history_caches(false)?;
        if key.host != c.host.id || self.session_record(&key.host, &key.conversation).is_none() {
            return Ok(());
        }
        let Some((conversation, available)) =
            self.read_live(key, |live| (live.base_conversation.clone(), live.available))
        else {
            return Ok(());
        };
        if self.cache_conversation(key, &conversation, available)?
            && let Some(message) = conversation
                .iter()
                .rev()
                .find(|m| m.tool().is_none() && !m.intermediate && !m.blocks.is_empty())
        {
            let preview = message.preview_text();
            if self
                .session_record(&key.host, &key.conversation)
                .is_some_and(|record| record.preview.chars().eq(preview.trim().chars().take(120)))
            {
                return Ok(());
            }
            self.save_preview(c, &key.conversation, &preview, false)
                .await?;
        }
        Ok(())
    }
    pub(super) async fn refresh_conversation_history(
        &self,
        c: &Connected,
        key: &ConversationKey,
        generation: u64,
    ) -> Result<(), AppError> {
        let Some(reference) = self.conversation_reference(key) else {
            return Ok(());
        };
        let Some((cached, resume, receipt)) = self.read_live(key, |live| {
            let receipt = live
                .history_notice
                .as_ref()
                .filter(|notice| live.history.is_some() && notice.has_receipt())
                .map(|notice| (notice.clone(), live.streamed.clone()));
            (live.history.clone(), live.history_resume.clone(), receipt)
        }) else {
            return Ok(());
        };
        // Hash and parse the streamed text outside the conversation state lock.
        let confirmed = receipt.and_then(|(notice, streamed)| {
            notice.confirm(&reference, cached.as_deref()?, &streamed)
        });
        let cwd = self
            .session_record(&key.host, &key.conversation)
            .and_then(|record| record.cwd);
        let history = if let Some(confirmed) = confirmed {
            confirmed
        } else if let Some(resume) = resume.filter(|_| cached.is_none()) {
            history::resume_with_cwd(&c.ssh, &reference, resume, cwd.as_deref()).await
        } else {
            history::follow_with_cwd(&c.ssh, &reference, cached, cwd.as_deref()).await
        };
        if self.generation.load(Ordering::SeqCst) == generation
            && self.observer.history_visible()
            && self.selected().as_ref() == Some(key)
        {
            self.present_history(key, &history);
            self.publish_history_interest();
            self.record_history(c, key).await?;
        }
        Ok(())
    }

    pub(super) fn publish_history_interest(&self) {
        let selected = self
            .observer
            .history_visible()
            .then(|| self.selected())
            .flatten();
        let receipts = selected
            .as_ref()
            .map(|key| kite_agent::sessions::HistoryInterest {
                cursor: self
                    .read_live(key, |live| live.history.as_ref()?.receipt_cursor())
                    .flatten(),
            });
        let history = selected.map(|key| key.conversation);
        self.workspace_interest.send_if_modified(|interest| {
            if interest.history == history && interest.history_receipts == receipts {
                return false;
            }
            interest.history = history;
            interest.history_receipts = receipts;
            true
        });
    }
    pub(super) fn restart_history_source(&self, generation: u64) {
        self.cancel_selected_history_source();
        self.ensure_history_source(generation);
        self.workspace_wake.notify_one();
    }
    /// History must not wait behind model discovery, terminal reads or quota RPCs.
    pub(super) fn ensure_history_source(&self, generation: u64) {
        if !self.observer.history_visible() {
            return;
        }
        let Some(key) = self.selected() else {
            return;
        };
        let expected_source = self.conversation_reference(&key).is_some();
        let weak = self.self_weak.clone();
        self.update_live(&key, |live| {
            if live
                .source_job
                .as_ref()
                .is_some_and(|job| !job.is_finished())
            {
                return;
            }
            if !live.available && expected_source {
                live.history_status.loading = true;
            }
            let key = key.clone();
            let wake = live.history_wake.clone();
            live.source_job = Some(tokio::spawn(async move {
                let mut retry_delay = Duration::from_secs(1);
                loop {
                    let Some(core) = weak.upgrade() else {
                        break;
                    };
                    if core.generation.load(Ordering::SeqCst) != generation
                        || !core.observer.history_visible()
                        || core.selected().as_ref() != Some(&key)
                    {
                        break;
                    }
                    let Ok(connection) = core.connection() else {
                        break;
                    };
                    let started = tokio::time::Instant::now();
                    let refresh_result = core
                        .refresh_conversation_history(&connection, &key, generation)
                        .await;
                    if let Err(error) = &refresh_result
                        && core.selected().as_ref() == Some(&key)
                    {
                        core.report(error);
                    }
                    let failed = refresh_result.is_err()
                        || core.read_live(&key, |live| live.history_status.failed) == Some(true);
                    let needs_gap_drain = core.read_live(&key, |live| {
                        live.transcript.has_interior_gap() && !live.transcript.failed()
                    }) == Some(true);
                    if needs_gap_drain {
                        core.request_history_page(&key);
                    }
                    drop(core);
                    if failed {
                        // Retry transient history::follow failures with bounded backoff (B-C3).
                        tokio::select! {
                            _ = wake.notified() => {
                                retry_delay = Duration::from_secs(1);
                            }
                            _ = tokio::time::sleep(retry_delay) => {
                                retry_delay = (retry_delay * 2).min(Duration::from_secs(16));
                            }
                        }
                    } else {
                        retry_delay = Duration::from_secs(1);
                        wake.notified().await;
                        tokio::time::sleep_until(started + Duration::from_secs(2)).await;
                    }
                }
            }));
        });
    }
    pub async fn open_session(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let host = core
                .snapshot()
                .selected_host
                .ok_or_else(|| AppError::State("host unavailable".into()))?;
            core.session_record(&host, &id)
                .ok_or_else(|| AppError::State("session unavailable".into()))?;
            lock(&core.session_book)
                .selected
                .insert(host.clone(), Some(id.clone()));
            core.persist_session_book()?;
            core.select(Some(ConversationKey::new(&host, &id)), |_| {});
            drop(_guard);
            if core.connection().is_ok() {
                core.restart_history_source(core.generation.load(Ordering::SeqCst));
            }
            Ok(())
        })
        .await
    }
    pub(super) fn install_opened_record(
        &self,
        host: &str,
        record: &Record,
        revision: Option<u64>,
        allow_insert: bool,
    ) -> Result<Option<Record>, AppError> {
        if record.archived {
            return Ok(None);
        }
        let snapshot = self.snapshot();
        if snapshot.selected_host.as_deref() == Some(host)
            && let Some(agent) = snapshot.agents.iter().find(|agent| record.matches(agent))
        {
            let pane = ConversationKey::new(host, &agent.terminal_id);
            if self.read_live(&pane, |_| ()).is_some() {
                let key = ConversationKey::new(host, &record.id);
                if let Some(seed) = self.live_seed(&key) {
                    lock(&self.state).live.open(&key, Some(seed));
                }
            }
        }
        let mut book = lock(&self.session_book);
        if let Some(rev) = revision
            && book
                .revisions
                .get(host)
                .is_some_and(|existing| *existing > rev)
        {
            return Ok(book
                .catalogs
                .get(host)
                .and_then(|sessions| sessions.iter().find(|r| r.id == record.id && !r.archived))
                .cloned());
        }
        let existing_index = book
            .catalogs
            .get(host)
            .and_then(|sessions| sessions.iter().position(|r| r.id == record.id));
        if existing_index.is_none() && !allow_insert {
            return Ok(None);
        }
        let discovered_child =
            record.is_delegated_child() && !book.delegated_child(host, &record.id);
        let changed = match existing_index {
            Some(index) => {
                book.catalogs
                    .get(host)
                    .and_then(|sessions| sessions.get(index))
                    != Some(record)
                    || revision.is_some_and(|rev| book.revisions.get(host) != Some(&rev))
            }
            None => true,
        };
        if changed {
            match existing_index {
                Some(index) => {
                    if let Some(sessions) = book.catalogs.get_mut(host) {
                        sessions[index] = record.clone();
                    }
                }
                None => {
                    book.catalogs
                        .entry(host.into())
                        .or_default()
                        .push(record.clone());
                }
            }
            if let Some(rev) = revision {
                book.revisions.insert(host.into(), rev);
            }
        }
        drop(book);
        if changed {
            self.persist_session_book()?;
        }
        if discovered_child {
            self.prune_child_notices()?;
        }
        Ok(Some(record.clone()))
    }
    async fn finish_activated_session(
        self: &Arc<Self>,
        c: &Arc<Connected>,
        id: &str,
        opened: OpenedSession,
        allow_insert: bool,
    ) -> Result<(), AppError> {
        let key = ConversationKey::new(&c.host.id, id);
        let agent = opened.agent;
        let record = if opened.record.id == id
            && let Some(installed) = self.install_opened_record(
                &c.host.id,
                &opened.record,
                Some(opened.revision),
                allow_insert,
            )? {
            installed
        } else {
            let catalog = Repository::new(&c.ssh).read().await?;
            let catalog = self.install_catalog(&c.host.id, &catalog)?;
            catalog
                .sessions
                .into_iter()
                .find(|r| r.id == id && !r.archived)
                .ok_or_else(|| AppError::State("session no longer available".into()))?
        };
        if agent.agent_session.is_some() && !record.matches(&agent) {
            return Err(AppError::State(
                "session thread changed while opening".into(),
            ));
        }
        lock(&self.session_book)
            .selected
            .insert(c.host.id.clone(), Some(id.into()));
        self.persist_session_book()?;
        if agent.launch_pending {
            lock(&self.agent_starts).insert(
                agent.terminal_id.clone(),
                PendingAgentStart {
                    pane: agent.pane_id.clone(),
                    workspace: agent.workspace_id.clone(),
                    since: Instant::now(),
                    conversation: Some(key.clone()),
                },
            );
        }
        // session-open / session-create-open already verified this owner and returned its live agent.
        // Keep unrelated agents in place until the next inventory refresh.
        self.select_state(Some(key.clone()), |state| {
            state
                .snapshot
                .agents
                .retain(|a| a.terminal_id != agent.terminal_id && !record.matches(a));
            state.snapshot.agents.push(agent.clone());
            c.invalidate_provider_scan();
            self.update_session_rows(&mut state.snapshot, c, c.generation);
            state.snapshot.failure = None;
            if let Some(live) = state.live.get_mut(&key) {
                // A slow start returns before the pane reports its thread.
                live.launching = agent
                    .agent_session
                    .is_none()
                    .then(|| agent.terminal_id.clone());
            }
        });
        if agent.launch_pending || agent.agent_session.is_none() {
            self.network_wake.notify_one();
        } else {
            // Start the chat handshake now, without holding the command lock while it runs.
            let core = self.clone();
            let connection = c.clone();
            tokio::spawn(async move {
                if core.generation.load(Ordering::SeqCst) == connection.generation
                    && core.selected().as_ref() == Some(&key)
                {
                    core.refresh_composer(&connection, &key, &agent, connection.generation)
                        .await;
                }
            });
        }
        Ok(())
    }
    pub(super) async fn activate_session(
        self: &Arc<Self>,
        c: &Arc<Connected>,
        id: &str,
    ) -> Result<(), AppError> {
        if let Some(record) = self.session_record(&c.host.id, id)
            && !providers::registered(&record.provider)
        {
            return Err(AppError::State(
                "provider is not supported by this client version".into(),
            ));
        }
        let key = ConversationKey::new(&c.host.id, id);
        let opened = match Repository::new(&c.ssh)
            .open(id, c.terminal_path_arg())
            .await
        {
            Ok(opened) => opened,
            Err(error) => {
                self.update_state(|state| {
                    if state.selected.as_ref() == Some(&key) {
                        state.snapshot.failure = Some(Failure {
                            code: FailureCode::AgentStart,
                            details: error.to_string(),
                            username: c.host.username.clone(),
                            trusted: String::new(),
                            presented: String::new(),
                        });
                    }
                });
                return Err(error.into());
            }
        };
        self.finish_activated_session(c, id, opened, false).await
    }
    pub async fn resume_session(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            core.activate_session(&c, &id).await
        })
        .await
    }
    pub async fn archive_session(
        self: &Arc<Self>,
        id: String,
        archived: bool,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let before = core.snapshot();
            let catalog = Repository::new(&c.ssh).archive(&id, archived).await?;
            c.invalidate_provider_scan();
            if archived
                && let Some(record) = core.session_record(&c.host.id, &id)
                && !catalog.sessions.iter().any(|other| {
                    other.id != record.id
                        && !other.archived
                        && (record
                            .reference
                            .as_ref()
                            .zip(other.reference.as_ref())
                            .is_some_and(|(a, b)| a == b)
                            || (!record.pane_id.is_empty() && record.pane_id == other.pane_id))
                })
            {
                let key = AgentKey::for_source(
                    &c.host.id,
                    &record
                        .reference
                        .as_ref()
                        .map(ConversationKey::history_key)
                        .unwrap_or_else(|| fingerprint(&record.terminal_id)),
                );
                let _clients = core.chat_clients.lock().await;
                core.cancel_chat_connect(&key);
            }
            core.apply_session_archive(&c.host.id, &id, archived, &catalog, &before)?;
            let agents = core.snapshot().agents;
            drop(_guard);
            core.sync_sessions(
                &c,
                &agents,
                core.generation.load(Ordering::SeqCst),
                &mut CatalogCache::default(),
            )
            .await?;
            Ok(())
        })
        .await
    }

    pub async fn archive_and_release_session(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let before = core.snapshot();
            let record = core.session_record(&c.host.id, &id);
            let catalog = Repository::new(&c.ssh)
                .archive_and_release(&id, c.terminal_path_arg())
                .await?;
            c.invalidate_provider_scan();
            let shared_active = |record: &Record| {
                catalog.sessions.iter().any(|other| {
                    other.id != record.id
                        && !other.archived
                        && (record
                            .reference
                            .as_ref()
                            .zip(other.reference.as_ref())
                            .is_some_and(|(a, b)| a == b)
                            || (!record.pane_id.is_empty() && record.pane_id == other.pane_id))
                })
            };
            let released = record.as_ref().filter(|record| !shared_active(record));
            let agents: Vec<_> = before
                .agents
                .iter()
                .filter(|a| {
                    !released.is_some_and(|r| {
                        r.matches(a) || (!r.pane_id.is_empty() && r.pane_id == a.pane_id)
                    })
                })
                .cloned()
                .collect();
            if let Some(record) = released {
                let key = AgentKey::for_source(
                    &c.host.id,
                    &record
                        .reference
                        .as_ref()
                        .map(ConversationKey::history_key)
                        .unwrap_or_else(|| fingerprint(&record.terminal_id)),
                );
                let retired = {
                    let mut clients = core.chat_clients.lock().await;
                    core.cancel_chat_connect(&key);
                    lock(&core.chat_client_used).remove(&key);
                    clients.remove(&key)
                };
                drop(retired);
                lock(&core.chat_failures).remove(&key);
                lock(&core.paused_processes).remove(&pane_key(&c.host.id, &record.terminal_id));
                core.persist_pauses()?;
            }
            core.apply_session_archive_with_agents(
                &c.host.id,
                &id,
                true,
                &catalog,
                &before,
                Some(agents.clone()),
            )?;
            let generation = core.generation.load(Ordering::SeqCst);
            drop(_guard);
            core.sync_sessions(&c, &agents, generation, &mut CatalogCache::default())
                .await?;
            core.refresh_resources(&c, generation).await;
            Ok(())
        })
        .await
    }

    fn apply_session_archive(
        &self,
        host: &str,
        id: &str,
        archived: bool,
        catalog: &Catalog,
        before: &Snapshot,
    ) -> Result<(), AppError> {
        self.apply_session_archive_with_agents(host, id, archived, catalog, before, None)
    }

    fn apply_session_archive_with_agents(
        &self,
        host: &str,
        id: &str,
        archived: bool,
        catalog: &Catalog,
        before: &Snapshot,
        agents: Option<Vec<Agent>>,
    ) -> Result<(), AppError> {
        let catalog = self.install_catalog(host, catalog)?;
        if archived {
            self.clear_session_notices_sync(host, id)?;
        }
        let selected = archived && before.selected_session.as_deref() == Some(id);
        let next = if selected {
            next_session(&before.sessions, id, &catalog.sessions, before.session_sort)
        } else {
            before.selected_session.clone()
        };
        let git_workspaces = lock(&self.session_book).git_workspaces.get(host).cloned();
        let update = |s: &mut Snapshot| {
            if let Some(agents) = &agents {
                s.agents.clone_from(agents);
            }
            s.sessions = views_with_git(
                &catalog.sessions,
                &s.agents,
                s.session_sort,
                git_workspaces.as_ref(),
            );
        };
        if selected {
            lock(&self.session_book)
                .selected
                .insert(host.to_owned(), next.clone());
            self.persist_session_book()?;
            self.select(next.map(|id| ConversationKey::new(host, id)), update);
        } else {
            self.update(update);
        }
        Ok(())
    }

    pub async fn delete_session(
        self: &Arc<Self>,
        host_id: String,
        id: String,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let connection = core.connection()?;
            let record = core.session_record(&connection.host.id, &id);
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "session deletion belongs to another host".into(),
                ));
            }
            let before = core.snapshot();
            let catalog = Repository::new(&connection.ssh)
                .delete(&id, connection.terminal_path_arg())
                .await?;
            let agents: Vec<_> = core
                .snapshot()
                .agents
                .into_iter()
                .filter(|a| {
                    !record.as_ref().is_some_and(|r| {
                        r.matches(a) || (!r.pane_id.is_empty() && r.pane_id == a.pane_id)
                    })
                })
                .collect();
            core.apply_session_deletion(&connection.host.id, &id, &catalog, &before, agents)?;
            if let Some(record) = &record {
                let key = AgentKey::for_source(
                    &connection.host.id,
                    &record
                        .reference
                        .as_ref()
                        .map(ConversationKey::history_key)
                        .unwrap_or_else(|| fingerprint(&record.terminal_id)),
                );
                let retired = {
                    let mut clients = core.chat_clients.lock().await;
                    core.cancel_chat_connect(&key);
                    lock(&core.chat_client_used).remove(&key);
                    clients.remove(&key)
                };
                drop(retired);
                lock(&core.chat_failures).remove(&key);
                lock(&core.uploads).remove(&key);
                lock(&core.skill_drafts).remove(&key);
                lock(&core.paused_processes)
                    .remove(&pane_key(&connection.host.id, &record.terminal_id));
                core.persist_pauses()?;
            }
            connection.invalidate_provider_scan();
            core.refresh_resources(&connection, core.generation.load(Ordering::SeqCst))
                .await;
            Ok(())
        })
        .await
    }

    fn apply_session_deletion(
        &self,
        host: &str,
        id: &str,
        catalog: &Catalog,
        before: &Snapshot,
        agents: Vec<Agent>,
    ) -> Result<(), AppError> {
        let key = ConversationKey::new(host, id);
        let selected = self.selected().as_ref() == Some(&key);
        let catalog = self.install_catalog(host, catalog)?;
        self.clear_session_notices_sync(host, id)?;
        if catalog.sessions.iter().any(|record| record.id == id) {
            return Err(AppError::State(
                "the latest cached session catalog still lists the deleted session".into(),
            ));
        }
        let next = if selected {
            next_session(&before.sessions, id, &catalog.sessions, before.session_sort)
        } else {
            self.snapshot().selected_session
        };
        lock(&self.session_book)
            .selected
            .insert(host.into(), next.clone());
        self.update_state(|state| {
            state.live.forget(&key);
            state.pending_details.remove(id);
        });
        let git_workspaces = lock(&self.session_book).git_workspaces.get(host).cloned();
        let update = |snapshot: &mut Snapshot| {
            snapshot.sessions = views_with_git(
                &catalog.sessions,
                &agents,
                snapshot.session_sort,
                git_workspaces.as_ref(),
            );
            snapshot.agents = agents;
            if selected {
                snapshot.failure = None;
            }
        };
        if selected {
            self.select(next.map(|id| ConversationKey::new(host, id)), update);
        } else {
            self.update(update);
        }
        self.persist_session_book()?;
        Ok(())
    }

    pub async fn release_archived_sessions(
        self: &Arc<Self>,
        host_id: String,
    ) -> Result<SessionCleanup, AppError> {
        let core = self.clone();
        dispatch(async move {
            let _operation = core.operations.lock().await;
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "session cleanup belongs to another host".into(),
                ));
            }
            let output = connection
                .ssh
                .exec(
                    "\"$HOME/.local/bin/kite-node\" sessions release-archived",
                    &[],
                )
                .await?;
            if output.exit_status != Some(0) || output.stdout.len() > 65536 {
                return Err(AppError::State(
                    "archived session release unavailable".into(),
                ));
            }
            let result: SessionCleanup = serde_json::from_slice(&output.stdout)
                .map_err(|error| AppError::State(error.to_string()))?;
            core.refresh_resources(&connection, core.generation.load(Ordering::SeqCst))
                .await;
            Ok(result)
        })
        .await
    }
    pub async fn create_session(
        self: &Arc<Self>,
        provider: String,
        cwd: String,
        title: String,
    ) -> Result<(), AppError> {
        self.create_session_with_handoff(provider, cwd, title, None, false)
            .await
            .map(|_| ())
    }

    pub(super) async fn create_session_with_handoff(
        self: &Arc<Self>,
        provider: String,
        cwd: String,
        title: String,
        handoff: Option<SessionHandoffOrigin>,
        activate: bool,
    ) -> Result<String, AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            let cwd = cwd.trim();
            let title = title.trim();
            if !core.snapshot().providers.iter().any(|p| p.id == provider)
                || title.len() > 512
                || (!cwd.is_empty()
                    && (!cwd.starts_with('/')
                        || cwd.len() > 4096
                        || cwd.chars().any(char::is_control)))
            {
                return Err(AppError::State("invalid session parameters".into()));
            }
            let id = format!("{}{}", new_device_id()?, new_device_id()?);
            let cwd_opt = if cwd.is_empty() {
                None
            } else {
                Some(cwd.into())
            };
            if providers::managed(&provider) || activate {
                match Repository::new(&c.ssh)
                    .create_and_open(
                        id.clone(),
                        provider.clone(),
                        title.into(),
                        cwd_opt,
                        handoff,
                        c.terminal_path_arg(),
                    )
                    .await
                {
                    Ok(opened) => {
                        if providers::managed(&provider)
                            && let Err(error) =
                                core.inherit_session_model(&c.host.id, &provider, &id)
                        {
                            // The host already created the session. Keep opening it even if
                            // the local preference could not be saved.
                            core.report(&error);
                        }
                        c.invalidate_provider_scan();
                        core.finish_activated_session(&c, &id, opened, true).await?;
                        return Ok(id);
                    }
                    Err(error) => {
                        // Preserve legacy draft-row + FailureCode::AgentStart UX when the host
                        // created the draft record before session opening failed.
                        if let Ok(catalog) = Repository::new(&c.ssh).read().await
                            && catalog.sessions.iter().any(|r| r.id == id)
                        {
                            if providers::managed(&provider)
                                && let Err(inherit_err) =
                                    core.inherit_session_model(&c.host.id, &provider, &id)
                            {
                                core.report(&inherit_err);
                            }
                            c.invalidate_provider_scan();
                            let _ = core.install_catalog(&c.host.id, &catalog);
                            lock(&core.session_book)
                                .selected
                                .insert(c.host.id.clone(), Some(id.clone()));
                            let _ = core.persist_session_book();
                            let git_workspaces = lock(&core.session_book)
                                .git_workspaces
                                .get(&c.host.id)
                                .cloned();
                            core.select(Some(ConversationKey::new(&c.host.id, &id)), |s| {
                                s.sessions = views_with_git(
                                    &catalog.sessions,
                                    &s.agents,
                                    s.session_sort,
                                    git_workspaces.as_ref(),
                                );
                                s.failure = Some(Failure {
                                    code: FailureCode::AgentStart,
                                    details: error.to_string(),
                                    username: c.host.username.clone(),
                                    trusted: String::new(),
                                    presented: String::new(),
                                });
                            });
                        }
                        return Err(error.into());
                    }
                }
            }
            let catalog = Repository::new(&c.ssh)
                .create_with_handoff(id.clone(), provider.clone(), title.into(), cwd_opt, handoff)
                .await?;
            if providers::managed(&provider)
                && let Err(error) = core.inherit_session_model(&c.host.id, &provider, &id)
            {
                // The host already created the session. Keep opening it even if
                // the local preference could not be saved.
                core.report(&error);
            }
            c.invalidate_provider_scan();
            core.install_catalog(&c.host.id, &catalog)?;
            lock(&core.session_book)
                .selected
                .insert(c.host.id.clone(), Some(id.clone()));
            core.persist_session_book()?;
            let git_workspaces = lock(&core.session_book)
                .git_workspaces
                .get(&c.host.id)
                .cloned();
            core.select(Some(ConversationKey::new(&c.host.id, &id)), |s| {
                s.sessions = views_with_git(
                    &catalog.sessions,
                    &s.agents,
                    s.session_sort,
                    git_workspaces.as_ref(),
                );
                s.failure = None;
            });
            if providers::managed(&provider) || activate {
                core.activate_session(&c, &id).await?;
            }
            Ok(id)
        })
        .await
    }
    pub(super) async fn note_sent_prompt(
        &self,
        c: &Connected,
        agent: &Agent,
        item: &Item,
    ) -> Result<(), AppError> {
        let id = lock(&self.session_book)
            .catalogs
            .get(&c.host.id)
            .and_then(|records| records.iter().find(|r| r.matches(agent)))
            .map(|r| r.id.clone());
        if let Some(id) = id {
            let body = item.preview_text();
            let display = if body.trim().is_empty() {
                item.attachments()
                    .map(|f| f.name.as_str())
                    .collect::<Vec<_>>()
                    .join(", ")
            } else {
                body
            };
            self.save_preview(c, &id, &display, true).await?;
            self.record_history(c, &ConversationKey::new(&c.host.id, &id))
                .await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_subagent_tree_retains_edges_and_terminal_outcomes_without_stale_running_states() {
        let mut record = Record::draft("parent".into(), "codex".into(), "Parent".into(), None, 1);
        record.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "root-thread".into(),
        });
        record.subagents = vec![
            kite_agent::subagents::Subagent {
                id: "child".into(),
                parent_id: "root-thread".into(),
                name: "Worker".into(),
                task: "research".into(),
                status: "working".into(),
                updated_ms: 100,
            },
            kite_agent::subagents::Subagent {
                id: "grandchild".into(),
                parent_id: "child".into(),
                name: "Verifier".into(),
                task: "verify".into(),
                status: "done".into(),
                updated_ms: 90,
            },
        ];
        let restored: Record =
            serde_json::from_slice(&serde_json::to_vec(&record).unwrap()).unwrap();
        let saved = views(std::slice::from_ref(&restored), &[], SessionSort::default()).remove(0);
        assert_eq!(saved.subagents[0].status, "unknown");
        assert_eq!(saved.subagents[1].status, "done");
        assert_eq!(saved.subagents[1].parent_id, saved.subagents[0].id);
        let mut live: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id":"terminal","agent":"codex","agent_status":"working","workspace_id":"w","tab_id":"w:t1","pane_id":"hc:t1","revision":1,
            "agent_session":record.reference,"subagents":record.subagents.iter().map(|child| serde_json::json!({
                "id":child.id,"parent_id":child.parent_id,"name":child.name,"task":child.task,"updated_ms":child.updated_ms,
                "runtime_status":if child.status == "working" {"active"} else {"notLoaded"},"active_flags":[],"last_outcome":if child.status == "done" {Some("completed")}else{None},
            })).collect::<Vec<_>>(),
        })).unwrap();
        let current = views(
            std::slice::from_ref(&restored),
            std::slice::from_ref(&live),
            SessionSort::default(),
        )
        .remove(0);
        assert_eq!(current.subagents[0].status, "working");
        assert_eq!(current.agent_id.as_deref(), Some("terminal"));
        live.subagents = None;
        live.subagents_error = true;
        let unavailable = views(&[restored], &[live], SessionSort::default()).remove(0);
        assert!(unavailable.subagents_error);
        assert_eq!(unavailable.subagents[0].status, "unknown");
        assert_eq!(unavailable.subagents[1].status, "done");
        assert_eq!(unavailable.agent_id.as_deref(), Some("terminal"));
    }

    #[test]
    fn creation_order_does_not_move_on_activity_or_archive_and_ties_are_deterministic() {
        let mut records: Vec<_> = [("b", 10), ("c", 20), ("a", 10)]
            .into_iter()
            .map(|(id, created)| {
                Record::draft(id.into(), "codex".into(), id.to_uppercase(), None, created)
            })
            .collect();
        let ids = |sort| {
            views(&records, &[], sort)
                .into_iter()
                .map(|s| s.id)
                .collect::<Vec<_>>()
        };
        assert_eq!(ids(SessionSort::Newest), ["c", "a", "b"]);
        assert_eq!(ids(SessionSort::Oldest), ["a", "b", "c"]);
        assert_eq!(ids(SessionSort::Title), ["a", "b", "c"]);
        records[0].updated_ms = 9999;
        records[0].archived = true;
        records.reverse();
        let ids = |sort| {
            views(&records, &[], sort)
                .into_iter()
                .map(|s| s.id)
                .collect::<Vec<_>>()
        };
        assert_eq!(ids(SessionSort::Newest), ["c", "a", "b"]);
        assert_eq!(ids(SessionSort::RecentActivity), ["b", "c", "a"]);
    }

    #[test]
    fn removing_the_selection_uses_its_previous_neighbor_even_after_remote_reordering() {
        let mut records: Vec<_> = [("a", 30), ("b", 20), ("c", 10)]
            .into_iter()
            .map(|(id, created)| Record::draft(id.into(), "codex".into(), id.into(), None, created))
            .collect();
        let before = views(&records, &[], SessionSort::RecentActivity);
        records[1].archived = true;
        records[0].updated_ms = 1000;
        records[2].updated_ms = 999;
        assert_eq!(
            next_session(&before, "b", &records, SessionSort::RecentActivity).as_deref(),
            Some("c")
        );
        records.retain(|r| r.id != "c");
        assert_eq!(
            next_session(&before, "c", &records, SessionSort::Newest).as_deref(),
            Some("a")
        );
        records[0].archived = true;
        assert!(next_session(&before, "b", &records, SessionSort::Newest).is_none());
    }
    #[test]
    fn next_session_never_selects_delegated_children() {
        use kite_agent::sessions::{DelegationPolicy, SessionDelegation, SessionParent};

        let mut parent = Record::draft("parent".into(), "codex".into(), "Parent".into(), None, 30);
        let mut child = Record::draft("child".into(), "ply".into(), "Child".into(), None, 20);
        child.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "host".into(),
                session_id: "parent".into(),
                provider: Some("codex".into()),
            }),
            spawned_by: None,
            label: Some("Worker".into()),
            role: None,
            policy: DelegationPolicy::HumanInTheLoop,
            worktree_isolated: None,
            write_lock: None,
            inherited_from_parent: None,
        });
        let peer = Record::draft("peer".into(), "codex".into(), "Peer".into(), None, 10);
        let mut records = vec![parent.clone(), child.clone(), peer];
        let before = views(&records, &[], SessionSort::Newest);
        assert!(before[1].delegated_child);
        records[0].archived = true;
        assert_eq!(
            next_session(&before, "parent", &records, SessionSort::Newest).as_deref(),
            Some("peer")
        );
        records.retain(|r| r.id != "peer");
        parent.archived = true;
        records[0] = parent;
        assert!(next_session(&before, "parent", &records, SessionSort::Newest).is_none());
    }
    struct Secrets;
    impl SecretStorage for Secrets {
        fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
            Ok(None)
        }
        fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
            Ok(())
        }
    }
    struct Silent;
    impl Observer for Silent {
        fn changed(&self, _: Snapshot) {}
    }
    #[test]
    fn archiving_publishes_the_new_list_and_neighbor_cache_without_disturbing_other_selection() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let mut records: Vec<_> = [("a", 30), ("b", 20), ("c", 10)]
            .into_iter()
            .map(|(id, created)| Record::draft(id.into(), "codex".into(), id.into(), None, created))
            .collect();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 0,
                now_ms: 0,
                sessions: records.clone(),
            },
        )
        .unwrap();
        core.select(Some(ConversationKey::new("host", "b")), |s| {
            s.selected_host = Some("host".into());
            s.sessions = views(&records, &[], SessionSort::Newest);
        });
        let before = core.snapshot();
        let messages = Arc::new(vec![Arc::new(Item::new(
            "cached-next".into(),
            Role::Assistant,
            vec![Block::Text("Next conversation".into())],
        ))]);
        core.cache_conversation(&ConversationKey::new("host", "c"), &messages, true)
            .unwrap();
        records[1].archived = true;
        records[0].updated_ms = 9999;
        let catalog = Catalog {
            revision: 1,
            now_ms: 1,
            sessions: records.clone(),
        };
        core.apply_session_archive("host", "b", true, &catalog, &before)
            .unwrap();
        assert_eq!(core.snapshot().selected_session.as_deref(), Some("c"));
        assert_eq!(core.snapshot().conversation[0].text(), "Next conversation");
        assert!(
            core.snapshot()
                .sessions
                .iter()
                .find(|s| s.id == "b")
                .unwrap()
                .archived
        );
        records[0].archived = true;
        let before = core.snapshot();
        core.apply_session_archive(
            "host",
            "a",
            true,
            &Catalog {
                revision: 2,
                now_ms: 2,
                sessions: records,
            },
            &before,
        )
        .unwrap();
        assert_eq!(core.snapshot().selected_session.as_deref(), Some("c"));
    }
    #[test]
    fn session_attention_survives_turn_completion_and_resolves_from_fresh_controls() {
        let mut agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id":"terminal", "agent_status":"done", "workspace_id":"workspace", "tab_id":"tab", "pane_id":"hc:t1", "revision":1
        })).unwrap();
        let mut runtime = kite_agent::interaction::RuntimeState::default();
        assert_eq!(
            activity_status(&agent, false, true, Some(&runtime)),
            "question"
        );
        assert_eq!(
            activity_status(&agent, false, false, Some(&runtime)),
            "done"
        );
        runtime.begin();
        assert_eq!(
            activity_status(&agent, false, false, Some(&runtime)),
            "working"
        );
        assert_eq!(
            activity_status(&agent, true, true, Some(&runtime)),
            "paused"
        );
        runtime.failed("failure".into());
        assert_eq!(
            activity_status(&agent, false, false, Some(&runtime)),
            "failed"
        );
        agent.launch_pending = true;
        assert_eq!(
            activity_status(&agent, false, true, Some(&runtime)),
            "starting"
        );
        agent.launch_pending = false;
        agent.agent_status = "blocked".into();
        assert_eq!(activity_status(&agent, false, false, None), "blocked");
    }
    #[test]
    fn the_selected_agent_is_derived_from_the_selected_conversation() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id":"terminal", "agent":"codex", "agent_status":"idle", "workspace_id":"w", "tab_id":"t", "pane_id":"p", "revision":1,
            "agent_session":{"source":"kite:codex","agent":"codex","kind":"id","value":"thread"}
        })).unwrap();
        let mut record = Record::draft("saved".into(), "codex".into(), "topic".into(), None, 1);
        record.reference = agent.agent_session.clone();
        let install = |revision, record: &Record| {
            core.install_catalog(
                "host",
                &Catalog {
                    revision,
                    now_ms: 1,
                    sessions: vec![record.clone()],
                },
            )
            .unwrap();
        };
        install(1, &record);
        core.select(Some(ConversationKey::new("host", "saved")), |s| {
            s.selected_host = Some("host".into());
            s.agents = vec![agent.clone()];
        });
        let selected = core.snapshot();
        assert_eq!(selected.selected_session.as_deref(), Some("saved"));
        assert_eq!(selected.selected_agent.as_deref(), Some("terminal"));
        assert_eq!(selected.conversation_context(), "host/saved");
        record.archived = true;
        install(2, &record);
        core.update(|_| {});
        let archived = core.snapshot();
        assert_eq!(archived.selected_session.as_deref(), Some("saved"));
        assert!(archived.selected_agent.is_none());
        record.archived = false;
        install(3, &record);
        core.update(|s| s.agents.clear());
        assert!(core.snapshot().selected_agent.is_none());
        // A pane without a record yet is selected by its terminal.
        let mut unrecorded = agent.clone();
        unrecorded.terminal_id = "unrecorded-terminal".into();
        unrecorded.agent_session.as_mut().unwrap().value = "unrecorded-thread".into();
        core.select(
            Some(ConversationKey::new("host", &unrecorded.terminal_id)),
            |s| {
                s.agents = vec![unrecorded];
            },
        );
        let pane = core.snapshot();
        assert!(pane.selected_session.is_none());
        assert_eq!(pane.selected_agent.as_deref(), Some("unrecorded-terminal"));
        assert_eq!(pane.conversation_context(), "host/unrecorded-terminal");
        // A selection never survives on another host.
        core.update(|s| s.selected_host = Some("other".into()));
        let other = core.snapshot();
        assert!(other.selected_agent.is_none() && other.selected_session.is_none());
        assert_eq!(other.conversation_context(), "other/");
    }
    #[test]
    fn stale_poll_results_cannot_undo_an_archive() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let record = Record::draft("a".into(), "codex".into(), "topic".into(), None, 1);
        let old = Catalog {
            revision: 1,
            now_ms: 1,
            sessions: vec![record.clone()],
        };
        core.install_catalog("host", &old).unwrap();
        let mut archived = record;
        archived.archived = true;
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 2,
                sessions: vec![archived],
            },
        )
        .unwrap();
        let effective = core.install_catalog("host", &old).unwrap();
        assert_eq!(effective.revision, 2);
        assert!(effective.sessions[0].archived);
    }
    #[test]
    fn deletion_does_not_clear_a_session_from_a_divergent_newer_cache() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "target");
        let record = Record::draft("target".into(), "codex".into(), "Topic".into(), None, 1);
        let cached = Catalog {
            revision: 3,
            now_ms: 3,
            sessions: vec![record.clone()],
        };
        core.install_catalog("host", &cached).unwrap();
        core.select(Some(key.clone()), |s| {
            s.selected_host = Some("host".into());
            s.sessions = views(&cached.sessions, &s.agents, s.session_sort);
        });
        let before = core.snapshot();
        let receipt = Catalog {
            revision: 2,
            now_ms: 2,
            sessions: vec![],
        };
        let error = core
            .apply_session_deletion("host", "target", &receipt, &before, vec![])
            .unwrap_err();
        assert!(
            matches!(error, AppError::State(details) if details.contains("latest cached session catalog"))
        );
        assert_eq!(core.snapshot().revision, before.revision);
        assert_eq!(core.session_record("host", "target"), Some(record));
        assert_eq!(core.selected(), Some(key));
    }
    #[test]
    fn deleting_the_selected_session_clears_its_cache_and_selects_the_next_active_record() {
        let directory = tempfile::tempdir().unwrap();
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
        let removed = Record::draft("removed".into(), "codex".into(), "removed".into(), None, 2);
        let next = Record::draft("next".into(), "codex".into(), "next".into(), None, 1);
        let newer = Record::draft("newer".into(), "codex".into(), "newer".into(), None, 3);
        let mut archived = Record::draft(
            "archived".into(),
            "codex".into(),
            "archived".into(),
            None,
            4,
        );
        archived.archived = true;
        let previous = Catalog {
            revision: 1,
            now_ms: 1,
            sessions: vec![removed, next.clone(), newer.clone(), archived.clone()],
        };
        core.install_catalog("host", &previous).unwrap();
        core.select(Some(ConversationKey::new("host", "removed")), |s| {
            s.selected_host = Some("host".into());
            s.sessions = views(&previous.sessions, &s.agents, s.session_sort);
        });
        let messages = Arc::new(vec![Arc::new(Item::new(
            "old".into(),
            Role::Assistant,
            vec![Block::Text("old conversation".into())],
        ))]);
        core.cache_conversation(&ConversationKey::new("host", "removed"), &messages, true)
            .unwrap();
        core.flush_history_caches(true).unwrap();
        let key = ConversationKey::new("host", "removed").cache_key();
        let latest = Catalog {
            revision: 2,
            now_ms: 2,
            sessions: vec![next, newer, archived],
        };
        let before = core.snapshot();
        // A poll can see and publish the deletion before the command returns.
        core.install_catalog("host", &latest).unwrap();
        core.update(|s| s.sessions = views(&latest.sessions, &s.agents, s.session_sort));
        assert!(core.snapshot().selected_session.is_none());
        core.apply_session_deletion("host", "removed", &latest, &before, vec![])
            .unwrap();
        let snapshot = core.snapshot();
        assert_eq!(snapshot.selected_session.as_deref(), Some("next"));
        assert!(snapshot.selected_agent.is_none() && snapshot.conversation.is_empty());
        assert!(!lock(&core.session_book).histories.contains_key(&key));
        assert!(!lock(&core.dirty_histories).contains(&key));
        let store = lock(&core.store);
        assert!(
            store
                .as_ref()
                .unwrap()
                .read_document::<CachedConversation>(&ConversationKey::cache_document_of(&key))
                .unwrap()
                .is_none()
        );
        drop(store);
        assert!(
            !core
                .cache_conversation(&ConversationKey::new("host", "removed"), &messages, true)
                .unwrap()
        );
        core.flush_history_caches(true).unwrap();
        assert!(
            core.cached_history(&ConversationKey::new("host", "removed"))
                .is_none()
        );
        assert_eq!(
            core.install_catalog("host", &previous)
                .unwrap()
                .sessions
                .len(),
            3
        );
        let stored: SessionBook = lock(&core.store)
            .as_ref()
            .unwrap()
            .read_document("sessions")
            .unwrap()
            .unwrap();
        assert_eq!(stored.selected["host"].as_deref(), Some("next"));
    }
    #[test]
    fn deleting_a_background_or_last_session_keeps_selection_consistent() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let mut selected = Record::draft("selected".into(), "codex".into(), "".into(), None, 1);
        selected.terminal_id = "active".into();
        let agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id":"active","agent":"codex","agent_status":"idle","workspace_id":"w","tab_id":"t","pane_id":"p","revision":1
        })).unwrap();
        let background = Record::draft("background".into(), "codex".into(), "".into(), None, 2);
        core.install_catalog(
            "host",
            &Catalog {
                revision: 1,
                now_ms: 1,
                sessions: vec![selected.clone(), background],
            },
        )
        .unwrap();
        core.select(Some(ConversationKey::new("host", "selected")), |s| {
            s.selected_host = Some("host".into());
            s.agents = vec![agent.clone()];
        });
        core.apply_session_deletion(
            "host",
            "background",
            &Catalog {
                revision: 2,
                now_ms: 2,
                sessions: vec![selected],
            },
            &core.snapshot(),
            vec![agent],
        )
        .unwrap();
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some("selected")
        );
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("active"));
        core.apply_session_deletion(
            "host",
            "selected",
            &Catalog {
                revision: 3,
                now_ms: 3,
                sessions: vec![],
            },
            &core.snapshot(),
            vec![],
        )
        .unwrap();
        assert!(core.snapshot().selected_session.is_none());
        assert!(core.snapshot().selected_agent.is_none());
        assert!(core.snapshot().sessions.is_empty());
    }
    #[test]
    fn cached_archived_record_and_provider_survive_round_trip() {
        let mut record = Record::draft("a".into(), "claude".into(), "topic".into(), None, 1);
        record.archived = true;
        let mut book = SessionBook::default();
        book.catalogs.insert("host".into(), vec![record]);
        book.selected.insert("host".into(), Some("a".into()));
        let data = serde_json::to_vec(&book).unwrap();
        let restored: SessionBook = serde_json::from_slice(&data).unwrap();
        let view = views(&restored.catalogs["host"], &[], SessionSort::default())
            .pop()
            .unwrap();
        assert!(view.archived && view.agent_id.is_none() && !view.recorded);
        assert_eq!(view.provider, "claude");
        assert_eq!(restored.selected["host"], Some("a".into()));
    }
    #[test]
    fn an_empty_successful_or_failed_read_never_erases_a_nonempty_cache() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let message = Item::new(
            "old".into(),
            Role::Assistant,
            vec![Block::Text("retained history".into())],
        );
        let key = ConversationKey::new("host", "session");
        core.cache_conversation(&key, &Arc::new(vec![Arc::new(message.clone())]), true)
            .unwrap();
        for available in [true, false] {
            assert!(
                !core
                    .cache_conversation(&key, &Arc::new(Vec::new()), available)
                    .unwrap()
            );
            assert_eq!(
                lock(&core.session_book).histories[&key.cache_key()].messages,
                Arc::new(vec![Arc::new(message.clone())])
            );
        }
    }
    #[tokio::test]
    async fn old_inline_history_migrates_to_a_complete_independent_cache() {
        let directory = tempfile::tempdir().unwrap();
        let store = Store::open(directory.path()).unwrap();
        let conversation = ConversationKey::new("host", "session");
        let key = conversation.cache_key();
        // Written before typed blocks: every saved record must still open.
        let messages: Vec<serde_json::Value> = (0..10000)
            .map(|i| {
                serde_json::json!({
                    "id":format!("m-{i}"), "role":"Assistant", "text":format!("record {i}"),
                    "intermediate":false, "tool":null
                })
            })
            .collect();
        let record = Record::draft("session".into(), "codex".into(), "saved".into(), None, 1);
        let old = serde_json::json!({"catalogs":{"host":[record]},"selected":{"host":"session"},"revisions":{},"histories":{(key.clone()):{"messages":messages,"available":true,"viewed_ms":1}}});
        store.write_document("sessions", &old).unwrap();
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        core.initialize(
            directory.path().into(),
            "fixture".into(),
            LegacyImport {
                source: "migration".into(),
                host: Some(Host {
                    id: "host".into(),
                    host: "localhost".into(),
                    port: 22,
                    username: "fixture".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                }),
                trusted_keys: Vec::new(),
            },
        )
        .await
        .unwrap();
        assert_eq!(core.snapshot().conversation.len(), 10000);
        let stored: CachedConversation = store
            .read_document(&conversation.cache_document())
            .unwrap()
            .unwrap();
        assert_eq!(stored.messages.len(), 10000);
        let metadata: serde_json::Value = store.read_document("sessions").unwrap().unwrap();
        assert!(metadata.get("histories").is_none());
        assert_eq!(core.snapshot().conversation[0].id, "m-0");
        assert_eq!(core.snapshot().conversation[9999].id, "m-9999");
        assert_eq!(core.snapshot().conversation[9999].text(), "record 9999");
        lock(&core.session_book).histories.clear();
        assert_eq!(
            core.cached_history(&conversation).unwrap().messages.len(),
            10000
        );
    }
    #[test]
    fn memory_eviction_keeps_every_saved_conversation_file() {
        let directory = tempfile::tempdir().unwrap();
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
        for i in 0..16 {
            let records = Arc::new(vec![Arc::new(Item::new(
                format!("m-{i}"),
                Role::Assistant,
                vec![Block::Text(format!("conversation {i}"))],
            ))]);
            core.cache_conversation(
                &ConversationKey::new("host", format!("s-{i}")),
                &records,
                true,
            )
            .unwrap();
        }
        core.flush_history_caches(true).unwrap();
        assert!(lock(&core.session_book).histories.len() <= 4);
        for i in 0..16 {
            let cache = core
                .cached_history(&ConversationKey::new("host", format!("s-{i}")))
                .unwrap();
            assert_eq!(cache.messages[0].id, format!("m-{i}"));
            assert!(lock(&core.session_book).histories.len() <= 4);
        }
    }
}
