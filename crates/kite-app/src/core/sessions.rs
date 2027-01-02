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
#[derive(Clone, Debug)]
pub(super) struct PendingArchiveOverride {
    pub(super) archived: bool,
    pub(super) token: u64,
    pub(super) server_archived: bool,
}

#[derive(Clone, Debug)]
pub(super) enum OptimisticSelectionAction {
    /// Foreground active host: atomically CAS `selection_generation` from `expected_pre_gen`
    /// and advance to this host's next active session if the record is still selected.
    AdvanceLocal { expected_pre_gen: u64 },
    /// Foreground active host: atomically CAS `selection_generation` from `expected_pre_gen`
    /// and switch to `target` if the record is still selected.
    ForceLocalNext {
        target: Option<String>,
        expected_pre_gen: u64,
    },
    /// Background (non-selected) host: advance only that host's remembered selection without
    /// modifying global `selection_generation`, guarded against both generation bumps and
    /// same-generation selection commits via OCC `SelectionPremise`.
    AdvanceBackgroundLocal { premise: live::SelectionPremise },
    /// Do not change this runtime's selection.
    Keep,
}

pub(super) struct OptimisticArchivePlan {
    core: Arc<AppCore>,
    id: String,
    pub(super) connection: Arc<Connected>,
    pub(super) conn_generation: u64,
    pub(super) host: String,
    pub(super) token: u64,
    pub(super) actually_switched_local: bool,
    pub(super) prev_selected_key: Option<ConversationKey>,
    pub(super) post_selection_gen: u64,
    pub(super) book_dirty_seq: u64,
    pub(super) notices_dirty_seq: Option<u64>,
    armed: bool,
}

impl OptimisticArchivePlan {
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for OptimisticArchivePlan {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let rolled_back = {
            let mut book = lock(&self.core.session_book);
            let key = (self.host.clone(), self.id.clone());
            if book
                .pending_archive_overrides
                .get(&key)
                .is_some_and(|ov| ov.token == self.token)
            {
                let ov = book.pending_archive_overrides.remove(&key).unwrap();
                if let Some(sessions) = book.catalogs.get_mut(&self.host)
                    && let Some(existing) = sessions.iter_mut().find(|r| r.id == self.id)
                {
                    existing.archived = ov.server_archived;
                }
                Some((
                    book.catalogs.get(&self.host).cloned().unwrap_or_default(),
                    book.git_workspaces.get(&self.host).cloned(),
                ))
            } else {
                None
            }
        };
        if let Some((updated_records, git_workspaces)) = rolled_back {
            self.core.update(|s| {
                s.sessions = views_with_git(
                    &updated_records,
                    &s.agents,
                    s.session_sort,
                    git_workspaces.as_ref(),
                );
            });
            let seq = self.core.persister.mark_session_book_dirty();
            let core = self.core.clone();
            spawn_background(async move {
                let _ = core.flush_session_book_to(seq).await;
            });
        }
    }
}

struct ArchiveLockGuard {
    map: ArchiveLockMap,
    key: (String, String),
    guard: Option<tokio::sync::OwnedMutexGuard<()>>,
}

impl Drop for ArchiveLockGuard {
    fn drop(&mut self) {
        // Release the mutex guard BEFORE checking strong_count so idle entries are reclaimed.
        self.guard.take();
        let mut map = lock(&self.map);
        if map
            .get(&self.key)
            .is_some_and(|arc| Arc::strong_count(arc) == 1)
        {
            map.remove(&self.key);
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub(super) struct SessionBook {
    pub(super) catalogs: BTreeMap<String, Vec<Record>>,
    pub(super) selected: BTreeMap<String, Option<String>>,
    /// Highest full-catalog snapshot revision installed per host (`install_catalog`).
    pub(super) revisions: BTreeMap<String, u64>,
    /// Per-record confirmed revision from single-record RPC receipts (`catalog-archive`,
    /// `catalog-rename`, `catalog-note`, `session-open`), kept distinct from full-catalog
    /// `revisions[host]` so out-of-order receipts across different sessions never clobber
    /// each other or mask a same-revision full catalog snapshot.
    #[serde(default)]
    pub(super) record_revisions: BTreeMap<String, BTreeMap<String, u64>>,
    #[serde(default)]
    pub(super) machines: BTreeMap<String, String>,
    #[serde(default)]
    sorts: BTreeMap<String, SessionSort>,
    #[serde(default)]
    git_workspaces: BTreeMap<String, BTreeMap<String, kite_agent::sessions::GitWorkspace>>,
    #[serde(default, skip_serializing)]
    pub(super) histories: BTreeMap<String, CachedConversation>,
    #[serde(skip)]
    pub(super) pending_archive_overrides: BTreeMap<(String, String), PendingArchiveOverride>,
    #[serde(skip)]
    pub(super) next_archive_override_token: u64,
}
impl SessionBook {
    pub(super) fn record_revision(&self, host: &str, id: &str) -> u64 {
        self.record_revisions
            .get(host)
            .and_then(|map| map.get(id))
            .copied()
            .unwrap_or(0)
    }

    pub(super) fn effective_record_revision(&self, host: &str, id: &str) -> u64 {
        let full = self.revisions.get(host).copied().unwrap_or(0);
        full.max(self.record_revision(host, id))
    }

    pub(super) fn set_record_revision(&mut self, host: &str, id: &str, rev: u64) {
        let full = self.revisions.get(host).copied().unwrap_or(0);
        if rev <= full {
            return;
        }
        let entry = self
            .record_revisions
            .entry(host.to_owned())
            .or_default()
            .entry(id.to_owned())
            .or_insert(0);
        if rev > *entry {
            *entry = rev;
        }
    }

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

    /// True when at least one record on the key's host maps to `key` and every
    /// matching record (or record sharing its pane) is archived.
    pub(super) fn is_agent_key_archived_only(&self, key: &AgentKey) -> bool {
        let Some((host, _)) = key.as_str().split_once('/') else {
            return false;
        };
        let Some(records) = self.catalogs.get(host) else {
            return false;
        };
        let mut matched = false;
        for record in records {
            if AgentKey::from_record(host, record) == *key {
                matched = true;
                if !record.archived {
                    return false;
                }
                if !record.pane_id.is_empty()
                    && records
                        .iter()
                        .any(|other| !other.archived && other.pane_id == record.pane_id)
                {
                    return false;
                }
            }
        }
        matched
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

/// Cross-host deterministic next active non-child session in `workspace_session_order`
/// (next visible item first, then previous visible item, then any remaining item).
pub(super) fn next_workspace_session(
    snapshot: &Snapshot,
    host: &str,
    removed_id: &str,
) -> Option<ConversationKey> {
    let is_available = |key: &ConversationKey| -> bool {
        if key.host == host && key.conversation == removed_id {
            return false;
        }
        snapshot
            .host_connections
            .iter()
            .find(|ws| ws.host_id == key.host)
            .and_then(|ws| ws.sessions.iter().find(|s| s.id == key.conversation))
            .is_some_and(|s| !s.archived && !s.delegated_child)
    };
    let removed = ConversationKey::new(host, removed_id);
    let order = &snapshot.workspace_session_order;
    if let Some(at) = order.iter().position(|key| key == &removed)
        && let Some(next) = order[at + 1..]
            .iter()
            .chain(order[..at].iter().rev())
            .find(|key| is_available(key))
    {
        return Some(next.clone());
    }
    order.iter().find(|key| is_available(key)).cloned()
}

pub(super) fn is_record_selected_in_state(state: &CoreState, host: &str, record: &Record) -> bool {
    if state.snapshot.selected_host.as_deref() != Some(host) {
        return false;
    }
    if state.snapshot.selected_session.as_deref() == Some(record.id.as_str()) {
        return true;
    }
    if state.selected.as_ref().is_some_and(|key| {
        key.host == host
            && (key.conversation == record.id
                || (!record.terminal_id.is_empty() && key.conversation == record.terminal_id))
    }) {
        return true;
    }
    if let Some(selected_agent) = state.snapshot.selected_agent.as_deref()
        && state
            .snapshot
            .agents
            .iter()
            .any(|agent| agent.terminal_id == selected_agent && record.matches(agent))
    {
        return true;
    }
    false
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
        retired.extend(self.prune_archived_chat_clients(&mut clients));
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
        self.persister
            .persist_session_book_sync(&self.session_book, &self.store)
    }
    pub(super) async fn flush_session_book_to(&self, target_seq: u64) -> Result<(), AppError> {
        self.persister
            .flush_session_book_to(target_seq, self.session_book.clone(), self.store.clone())
            .await
    }
    pub(super) fn is_record_selected(&self, host: &str, record: &Record) -> bool {
        let state = lock(&self.state);
        is_record_selected_in_state(&state, host, record)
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
        let previous_sessions = book.catalogs.get(host).cloned().unwrap_or_default();
        let mut effective_sessions = Vec::with_capacity(catalog.sessions.len());
        for incoming in &catalog.sessions {
            let per_rec_rev = book.record_revision(host, &incoming.id);
            let prev_eff_rev = book.effective_record_revision(host, &incoming.id);
            let mut record = if per_rec_rev > catalog.revision
                && let Some(newer_local) = previous_sessions.iter().find(|r| r.id == incoming.id)
            {
                newer_local.clone()
            } else {
                incoming.clone()
            };
            if let Some(override_entry) = book
                .pending_archive_overrides
                .get_mut(&(host.to_owned(), record.id.clone()))
            {
                if catalog.revision > prev_eff_rev {
                    override_entry.server_archived = incoming.archived;
                }
                record.archived = override_entry.archived;
            }
            effective_sessions.push(record);
        }
        // Preserve newly opened/created records whose single-record confirmed revision is
        // strictly newer than this full catalog snapshot.
        for existing in &previous_sessions {
            if !effective_sessions.iter().any(|r| r.id == existing.id)
                && book.record_revision(host, &existing.id) > catalog.revision
            {
                effective_sessions.push(existing.clone());
            }
        }
        let changed = book.catalogs.get(host) != Some(&effective_sessions)
            || book.revisions.get(host) != Some(&catalog.revision);
        let removed_ids: Vec<_> = previous_sessions
            .iter()
            .filter(|record| !effective_sessions.iter().any(|r| r.id == record.id))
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
        if let Some(rec_revs) = book.record_revisions.get_mut(host) {
            rec_revs.retain(|id, rev| {
                *rev > catalog.revision && effective_sessions.iter().any(|r| &r.id == id)
            });
            if rec_revs.is_empty() {
                book.record_revisions.remove(host);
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
            book.catalogs
                .insert(host.into(), effective_sessions.clone());
            book.revisions.insert(host.into(), catalog.revision);
        }
        drop(book);
        if changed {
            self.persist_session_book()?;
        }
        // Reconcile notices on every catalog install: clears removed/newly-archived/child
        // sessions and brings cold push notices into the listable unread total (U1/§2.2).
        self.reconcile_notices()?;
        Ok(Catalog {
            revision: catalog.revision,
            now_ms: catalog.now_ms,
            sessions: effective_sessions,
        })
    }
    pub(super) fn session_record(&self, host: &str, id: &str) -> Option<Record> {
        lock(&self.session_book)
            .catalogs
            .get(host)?
            .iter()
            .find(|r| r.id == id)
            .cloned()
    }
    /// Atomically captures the selection premise (`intent_gen`, `commit_seq`, `selected`)
    /// alongside the preferred conversation under `AppCore.state -> session_book`, so a
    /// subsequent `commit_selection_if_premise` cannot overwrite a same-generation commit
    /// that intervened before publication.
    pub(super) fn preferred_conversation_with_premise(
        &self,
        host: &str,
        agents: &[Agent],
    ) -> (live::SelectionPremise, Option<ConversationKey>) {
        let state = lock(&self.state);
        let premise = live::SelectionPremise {
            intent_gen: self.selection_generation.load(Ordering::SeqCst),
            commit_seq: state.selection_commit_seq,
            selected: state.selected.clone(),
        };
        let book = lock(&self.session_book);
        let records = book
            .catalogs
            .get(host)
            .map(Vec::as_slice)
            .unwrap_or_default();
        let selected = state
            .snapshot
            .selected_session
            .as_ref()
            .or_else(|| book.selected.get(host).and_then(Option::as_ref));
        let preferred =
            if let Some(record) = selected.and_then(|id| records.iter().find(|r| &r.id == id)) {
                Some(ConversationKey::new(host, &record.id))
            } else {
                agents
                    .iter()
                    .find(|a| {
                        !records
                            .iter()
                            .any(|r| (r.archived || r.is_delegated_child()) && r.matches(a))
                    })
                    .map(|agent| {
                        let id = records
                            .iter()
                            .find(|r| r.matches(agent))
                            .map_or(&agent.terminal_id, |r| &r.id);
                        ConversationKey::new(host, id)
                    })
            };
        (premise, preferred)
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
        // Atomically capture selection premise (intent_gen, commit_seq, selected) and whether
        // the currently selected session was previously active BEFORE install_catalog runs.
        let (premise, prev_snapshot, prev_selected_active_id) = {
            let state = lock(&self.state);
            let premise = live::SelectionPremise {
                intent_gen: self.selection_generation.load(Ordering::SeqCst),
                commit_seq: state.selection_commit_seq,
                selected: state.selected.clone(),
            };
            let prev_snapshot = state.snapshot.clone();
            let book = lock(&self.session_book);
            let prev_selected_active_id = book
                .catalogs
                .get(&c.host.id)
                .and_then(|records| {
                    records
                        .iter()
                        .find(|r| !r.archived && is_record_selected_in_state(&state, &c.host.id, r))
                })
                .map(|r| r.id.clone());
            (premise, prev_snapshot, prev_selected_active_id)
        };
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
        let (cur_premise, current) = self.selection_premise_with_snapshot();
        if cur_premise != premise {
            self.update(update_rows);
            return Ok(());
        }
        if self.generation.load(Ordering::SeqCst) != generation
            || current.selected_host.as_deref() != Some(c.host.id.as_str())
        {
            return Ok(());
        }
        // If an active session transitioned externally from `archived: false -> true`
        // (via catalog-watch / another device), advance smoothly to the next active session.
        // Do NOT kick out a user who explicitly opened an already-archived session.
        let externally_archived_id = prev_selected_active_id
            .filter(|id| catalog.sessions.iter().any(|r| &r.id == id && r.archived));
        let mut selected = if let Some(archived_id) = externally_archived_id.as_deref() {
            next_session(
                &prev_snapshot.sessions,
                archived_id,
                &catalog.sessions,
                prev_snapshot.session_sort,
            )
        } else {
            current
                .selected_session
                .clone()
                .filter(|id| catalog.sessions.iter().any(|r| &r.id == id))
        };
        if externally_archived_id.is_none() {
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
        }
        let next = selected
            .as_ref()
            .or_else(|| {
                if externally_archived_id.is_some() {
                    None
                } else {
                    current
                        .selected_agent
                        .as_ref()
                        .filter(|id| agents.iter().any(|a| &a.terminal_id == *id))
                }
            })
            .map(|id| ConversationKey::new(&c.host.id, id));
        #[cfg(test)]
        {
            let hook = lock(&self.sync_after_premise_hook).take();
            if let Some((entered, release)) = hook {
                entered.notify_one();
                release.notified().await;
            }
        }
        let commit = self.commit_selection_if_premise(
            &premise,
            next,
            Some(live::SelectedPersistence {
                host: c.host.id.clone(),
                session_id: selected.clone(),
            }),
            |state, _applied| update_rows(&mut state.snapshot),
        );
        if !commit.applied {
            return Ok(());
        }
        if let Some(seq) = commit.book_dirty_seq {
            self.flush_session_book_to(seq).await?;
        }
        if externally_archived_id.is_some()
            && selected.is_some()
            && commit
                .commit_seq
                .is_some_and(|seq| self.selection_commit_matches(premise.intent_gen, seq))
        {
            self.restart_history_source(generation);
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
        touch_activity: bool,
    ) -> Result<(), AppError> {
        let repository = Repository::new(&c.ssh);
        if let Some((record, rev)) = repository
            .note_record(id, text, first_user, touch_activity)
            .await?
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
                // Compare against this record's effective confirmed revision (full catalog
                // revision or single-record revision) without bumping full-catalog `revisions[host]`.
                let prev_eff_rev = book.effective_record_revision(&c.host.id, &record.id);
                if rev >= prev_eff_rev {
                    let mut merged = record.clone();
                    let key = (c.host.id.clone(), record.id.clone());
                    if let Some(ov) = book.pending_archive_overrides.get_mut(&key) {
                        if rev > prev_eff_rev {
                            ov.server_archived = record.archived;
                        }
                        merged.archived = ov.archived;
                    }
                    if let Some(sessions) = book.catalogs.get_mut(&c.host.id)
                        && let Some(existing) = sessions.iter_mut().find(|r| r.id == merged.id)
                    {
                        *existing = merged;
                    }
                    book.set_record_revision(&c.host.id, &record.id, rev);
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
            self.save_preview(c, &key.conversation, &preview, false, false)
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
        let host = self
            .snapshot()
            .selected_host
            .ok_or_else(|| AppError::State("host unavailable".into()))?;
        self.session_record(&host, &id)
            .ok_or_else(|| AppError::State("session unavailable".into()))?;
        let target_gen = self.bump_selection_generation();
        self.open_session_for_generation(id, target_gen).await
    }

    pub(super) async fn open_session_for_generation(
        self: &Arc<Self>,
        id: String,
        target_gen: u64,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let host = core
                .snapshot()
                .selected_host
                .ok_or_else(|| AppError::State("host unavailable".into()))?;
            core.session_record(&host, &id)
                .ok_or_else(|| AppError::State("session unavailable".into()))?;
            #[cfg(test)]
            {
                let hook = lock(&core.open_before_commit_hook).take();
                if let Some((entered, release)) = hook {
                    entered.notify_one();
                    release.notified().await;
                }
            }
            if core.selection_generation.load(Ordering::SeqCst) != target_gen {
                return Ok(());
            }
            let commit = core.commit_selection_if_generation(
                target_gen,
                Some(ConversationKey::new(&host, &id)),
                Some(live::SelectedPersistence {
                    host,
                    session_id: Some(id),
                }),
                |_, _| {},
            );
            if !commit.applied {
                return Ok(());
            }
            if core.connection().is_ok()
                && commit
                    .commit_seq
                    .is_some_and(|seq| core.selection_commit_matches(target_gen, seq))
            {
                core.restart_history_source(core.generation.load(Ordering::SeqCst));
            }
            if let Some(seq) = commit.book_dirty_seq {
                core.flush_session_book_to(seq).await?;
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
        let prev_eff_rev = book.effective_record_revision(host, &record.id);
        if let Some(rev) = revision
            && prev_eff_rev > rev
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
        let mut merged = record.clone();
        if let Some(ov) = book
            .pending_archive_overrides
            .get_mut(&(host.to_owned(), record.id.clone()))
        {
            if revision.is_some_and(|rev| rev > prev_eff_rev) {
                ov.server_archived = record.archived;
            }
            merged.archived = ov.archived;
        }
        let discovered_child =
            merged.is_delegated_child() && !book.delegated_child(host, &merged.id);
        let changed = match existing_index {
            Some(index) => {
                book.catalogs
                    .get(host)
                    .and_then(|sessions| sessions.get(index))
                    != Some(&merged)
                    || revision
                        .is_some_and(|rev| rev > book.effective_record_revision(host, &merged.id))
            }
            None => true,
        };
        if changed {
            match existing_index {
                Some(index) => {
                    if let Some(sessions) = book.catalogs.get_mut(host) {
                        sessions[index] = merged.clone();
                    }
                }
                None => {
                    book.catalogs
                        .entry(host.into())
                        .or_default()
                        .push(merged.clone());
                }
            }
            if let Some(rev) = revision {
                book.set_record_revision(host, &merged.id, rev);
            }
        }
        drop(book);
        if changed {
            self.persist_session_book()?;
        }
        if discovered_child {
            self.prune_child_notices()?;
        }
        Ok(Some(merged))
    }
    async fn finish_activated_session(
        self: &Arc<Self>,
        c: &Arc<Connected>,
        id: &str,
        opened: OpenedSession,
        allow_insert: bool,
        intent_gen: u64,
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
        // Always install the live agent and rows, and atomically commit both in-memory selection
        // and `SessionBook.selected` under `self.state` ONLY if `intent_gen` still holds.
        let commit = self.commit_selection_if_generation(
            intent_gen,
            Some(key.clone()),
            Some(live::SelectedPersistence {
                host: c.host.id.clone(),
                session_id: Some(id.into()),
            }),
            |state, applied| {
                state
                    .snapshot
                    .agents
                    .retain(|a| a.terminal_id != agent.terminal_id && !record.matches(a));
                state.snapshot.agents.push(agent.clone());
                c.invalidate_provider_scan();
                self.update_session_rows(&mut state.snapshot, c, c.generation);
                if applied {
                    state.snapshot.failure = None;
                }
                if let Some(live) = state.live.get_mut(&key) {
                    // A slow start returns before the pane reports its thread.
                    live.launching = agent
                        .agent_session
                        .is_none()
                        .then(|| agent.terminal_id.clone());
                }
            },
        );
        if commit.applied {
            if let Some(seq) = commit.book_dirty_seq {
                self.flush_session_book_to(seq).await?;
            }
            if self.connection().is_ok()
                && commit
                    .commit_seq
                    .is_some_and(|seq| self.selection_commit_matches(intent_gen, seq))
            {
                self.restart_history_source(self.generation.load(Ordering::SeqCst));
            }
        }
        if agent.launch_pending || agent.agent_session.is_none() {
            self.network_wake.notify_one();
        } else if commit.applied
            && commit
                .commit_seq
                .is_some_and(|seq| self.selection_commit_matches(intent_gen, seq))
        {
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
    #[cfg(test)]
    pub(super) async fn activate_session(
        self: &Arc<Self>,
        c: &Arc<Connected>,
        id: &str,
    ) -> Result<(), AppError> {
        let intent_gen = self.bump_selection_generation();
        self.activate_session_for_generation(c, id, intent_gen)
            .await
    }

    pub(super) async fn activate_session_for_generation(
        self: &Arc<Self>,
        c: &Arc<Connected>,
        id: &str,
        intent_gen: u64,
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
        self.finish_activated_session(c, id, opened, false, intent_gen)
            .await
    }
    pub async fn resume_session(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        // Capture selection intent BEFORE waiting on `operations` or remote SSH `session-open`
        // so a concurrent `open_session(B)` during resume always wins.
        let intent_gen = self.bump_selection_generation();
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let c = core.connection()?;
            core.activate_session_for_generation(&c, &id, intent_gen)
                .await
        })
        .await
    }
    async fn acquire_archive_session_lock(&self, host: &str, id: &str) -> ArchiveLockGuard {
        let key = (host.to_owned(), id.to_owned());
        let mutex = {
            let mut locks = lock(&self.archive_locks);
            locks
                .entry(key.clone())
                .or_insert_with(|| Arc::new(AsyncMutex::new(())))
                .clone()
        };
        let guard = mutex.lock_owned().await;
        ArchiveLockGuard {
            map: self.archive_locks.clone(),
            key,
            guard: Some(guard),
        }
    }

    async fn retire_session_chat_clients(&self, host: &str, record: &Record) {
        let mut keys = vec![AgentKey::from_record(host, record)];
        {
            let state = lock(&self.state);
            for agent in &state.snapshot.agents {
                if record.matches(agent)
                    || (!record.pane_id.is_empty() && record.pane_id == agent.pane_id)
                {
                    let live_key = AgentKey::new(host, agent);
                    if !keys.contains(&live_key) {
                        keys.push(live_key);
                    }
                }
            }
        }
        let retired = {
            let mut clients = self.chat_clients.lock().await;
            let mut removed = Vec::new();
            for key in &keys {
                self.cancel_chat_connect(key);
                lock(&self.chat_client_used).remove(key);
                if let Some(client) = clients.remove(key) {
                    removed.push(client);
                }
            }
            removed
        };
        drop(retired);
        let mut failures = lock(&self.chat_failures);
        for key in &keys {
            failures.remove(key);
        }
    }

    pub(super) async fn begin_optimistic_archive(
        self: &Arc<Self>,
        id: String,
        archived: bool,
        selection_action: OptimisticSelectionAction,
    ) -> Result<OptimisticArchivePlan, AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            let host = c.host.id.clone();
            let conn_generation = c.generation;

            let (before_record, token, archived_only, updated_records, git_workspaces) = {
                let mut book = lock(&core.session_book);
                let Some(sessions) = book.catalogs.get_mut(&host) else {
                    return Err(AppError::State("session unavailable".into()));
                };
                let Some(record) = sessions.iter_mut().find(|r| r.id == id) else {
                    return Err(AppError::State("session unavailable".into()));
                };
                let before_record = record.clone();
                record.archived = archived;
                let token = book.next_archive_override_token.wrapping_add(1);
                book.next_archive_override_token = token;
                let server_archived = book
                    .pending_archive_overrides
                    .get(&(host.clone(), id.clone()))
                    .map(|existing| existing.server_archived)
                    .unwrap_or(before_record.archived);
                book.pending_archive_overrides.insert(
                    (host.clone(), id.clone()),
                    PendingArchiveOverride {
                        archived,
                        token,
                        server_archived,
                    },
                );
                let archived_only = archived && book.is_archived_only(&host, &id);
                let updated_records = book.catalogs.get(&host).cloned().unwrap_or_default();
                let git_workspaces = book.git_workspaces.get(&host).cloned();
                (
                    before_record,
                    token,
                    archived_only,
                    updated_records,
                    git_workspaces,
                )
            };

            let (was_selected_local, prev_selected_key, prev_sessions, prev_sort) = {
                let state = lock(&core.state);
                (
                    is_record_selected_in_state(&state, &host, &before_record),
                    state.selected.clone(),
                    state.snapshot.sessions.clone(),
                    state.snapshot.session_sort,
                )
            };

            let update_rows = |s: &mut Snapshot| {
                s.sessions = views_with_git(
                    &updated_records,
                    &s.agents,
                    s.session_sort,
                    git_workspaces.as_ref(),
                );
            };

            let (actually_switched_local, post_selection_gen) = if archived && was_selected_local {
                match selection_action {
                    OptimisticSelectionAction::AdvanceLocal { expected_pre_gen } => {
                        let next_id =
                            next_session(&prev_sessions, &id, &updated_records, prev_sort);
                        let next_gen = expected_pre_gen.wrapping_add(1);
                        let commit = core.commit_selection_cas_generation(
                            expected_pre_gen,
                            next_gen,
                            next_id.as_ref().map(|nid| ConversationKey::new(&host, nid)),
                            Some(live::SelectedPersistence {
                                host: host.clone(),
                                session_id: next_id.clone(),
                            }),
                            |state| is_record_selected_in_state(state, &host, &before_record),
                            |state, _applied| update_rows(&mut state.snapshot),
                        );
                        if commit.applied {
                            if next_id.is_some()
                                && core.connection().is_ok()
                                && commit
                                    .commit_seq
                                    .is_some_and(|seq| core.selection_commit_matches(next_gen, seq))
                            {
                                core.restart_history_source(core.generation.load(Ordering::SeqCst));
                            }
                            (true, next_gen)
                        } else {
                            (false, core.selection_generation.load(Ordering::SeqCst))
                        }
                    }
                    OptimisticSelectionAction::ForceLocalNext {
                        target,
                        expected_pre_gen,
                    } => {
                        let next_gen = expected_pre_gen.wrapping_add(1);
                        let commit = core.commit_selection_cas_generation(
                            expected_pre_gen,
                            next_gen,
                            target.as_ref().map(|nid| ConversationKey::new(&host, nid)),
                            Some(live::SelectedPersistence {
                                host: host.clone(),
                                session_id: target.clone(),
                            }),
                            |state| is_record_selected_in_state(state, &host, &before_record),
                            |state, _applied| update_rows(&mut state.snapshot),
                        );
                        if commit.applied {
                            if target.is_some()
                                && core.connection().is_ok()
                                && commit
                                    .commit_seq
                                    .is_some_and(|seq| core.selection_commit_matches(next_gen, seq))
                            {
                                core.restart_history_source(core.generation.load(Ordering::SeqCst));
                            }
                            (true, next_gen)
                        } else {
                            (false, core.selection_generation.load(Ordering::SeqCst))
                        }
                    }
                    OptimisticSelectionAction::AdvanceBackgroundLocal { premise } => {
                        let next_id =
                            next_session(&prev_sessions, &id, &updated_records, prev_sort);
                        core.commit_selection_if_premise(
                            &premise,
                            next_id.as_ref().map(|nid| ConversationKey::new(&host, nid)),
                            Some(live::SelectedPersistence {
                                host: host.clone(),
                                session_id: next_id,
                            }),
                            |state, _applied| update_rows(&mut state.snapshot),
                        );
                        (false, core.selection_generation.load(Ordering::SeqCst))
                    }
                    OptimisticSelectionAction::Keep => {
                        core.update(update_rows);
                        (false, core.selection_generation.load(Ordering::SeqCst))
                    }
                }
            } else {
                core.update(update_rows);
                (false, core.selection_generation.load(Ordering::SeqCst))
            };

            let book_dirty_seq = core.persister.mark_session_book_dirty();
            let notices_dirty_seq = if archived {
                core.clear_session_notices_in_memory(&host, &id)
            } else {
                None
            };

            let plan = OptimisticArchivePlan {
                core: core.clone(),
                id,
                connection: c,
                conn_generation,
                host: host.clone(),
                token,
                actually_switched_local,
                prev_selected_key,
                post_selection_gen,
                book_dirty_seq,
                notices_dirty_seq,
                armed: true,
            };

            if archived_only {
                core.retire_session_chat_clients(&host, &before_record)
                    .await;
            }

            Ok(plan)
        })
        .await
    }

    pub(super) async fn finish_optimistic_archive(
        self: &Arc<Self>,
        mut plan: OptimisticArchivePlan,
        id: String,
        archived: bool,
        expected_selection_gen: u64,
    ) -> Result<(), (AppError, bool)> {
        let core = self.clone();
        let outcome = dispatch(async move {
            let _session_guard = core.acquire_archive_session_lock(&plan.host, &id).await;

            // Overlap initial background disk persistence with the single atomic remote RPC.
            let flush_book = core.flush_session_book_to(plan.book_dirty_seq);
            let flush_notices = async {
                if let Some(seq) = plan.notices_dirty_seq {
                    let _ = core.flush_notifications_to(seq).await;
                }
            };
            let repository = Repository::new(&plan.connection.ssh);
            let rpc = repository.archive(&id, archived);
            let (book_res, _, rpc_res) = tokio::join!(flush_book, flush_notices, rpc);
            if let Err(error) = book_res {
                log::warn!("optimistic session book flush failed: {error}");
            }

            // Reconcile or roll back explicitly below; disarm Drop guard before mutating state.
            plan.disarm();

            match rpc_res {
                Ok((receipt_record, rev)) => {
                    plan.connection.invalidate_provider_scan();
                    let changed = {
                        let mut book = lock(&core.session_book);
                        let key = (plan.host.clone(), id.clone());
                        let mut changed = false;
                        // Compare against THIS record's effective confirmed revision (never bump
                        // full-catalog `revisions[host]` from a single-record receipt!).
                        let prev_eff_rev = book.effective_record_revision(&plan.host, &id);
                        let is_current_rev = rev >= prev_eff_rev;
                        match book.pending_archive_overrides.get(&key).cloned() {
                            Some(ov) if ov.token == plan.token => {
                                book.pending_archive_overrides.remove(&key);
                                if is_current_rev {
                                    if let Some(sessions) = book.catalogs.get_mut(&plan.host)
                                        && let Some(existing) =
                                            sessions.iter_mut().find(|r| r.id == receipt_record.id)
                                        && *existing != receipt_record
                                    {
                                        *existing = receipt_record;
                                        changed = true;
                                    }
                                    if rev > prev_eff_rev {
                                        book.set_record_revision(&plan.host, &id, rev);
                                        changed = true;
                                    }
                                } else if let Some(sessions) = book.catalogs.get_mut(&plan.host)
                                    && let Some(existing) = sessions.iter_mut().find(|r| r.id == id)
                                    && existing.archived != ov.server_archived
                                {
                                    existing.archived = ov.server_archived;
                                    changed = true;
                                }
                            }
                            Some(mut ov) => {
                                // A newer local toggle superseded our token: record server truth
                                // without clobbering the newer optimistic archived state.
                                if is_current_rev {
                                    ov.server_archived = receipt_record.archived;
                                    let desired_archived = ov.archived;
                                    book.pending_archive_overrides.insert(key, ov);
                                    if let Some(sessions) = book.catalogs.get_mut(&plan.host)
                                        && let Some(existing) =
                                            sessions.iter_mut().find(|r| r.id == receipt_record.id)
                                    {
                                        let mut merged = receipt_record;
                                        merged.archived = desired_archived;
                                        if *existing != merged {
                                            *existing = merged;
                                            changed = true;
                                        }
                                    }
                                    if rev > prev_eff_rev {
                                        book.set_record_revision(&plan.host, &id, rev);
                                        changed = true;
                                    }
                                }
                            }
                            None => {
                                if is_current_rev {
                                    if let Some(sessions) = book.catalogs.get_mut(&plan.host)
                                        && let Some(existing) =
                                            sessions.iter_mut().find(|r| r.id == receipt_record.id)
                                        && *existing != receipt_record
                                    {
                                        *existing = receipt_record;
                                        changed = true;
                                    }
                                    if rev > prev_eff_rev {
                                        book.set_record_revision(&plan.host, &id, rev);
                                        changed = true;
                                    }
                                }
                            }
                        }
                        changed
                    };
                    if changed {
                        let seq = core.persister.mark_session_book_dirty();
                        core.update(|s| {
                            core.update_session_rows(s, &plan.connection, plan.conn_generation)
                        });
                        if let Err(error) = core.flush_session_book_to(seq).await {
                            log::warn!("session archive receipt flush failed: {error}");
                        }
                    }
                    Ok(Ok(()))
                }
                Err(error) => {
                    let rolled_back = {
                        let mut book = lock(&core.session_book);
                        let key = (plan.host.clone(), id.clone());
                        if book
                            .pending_archive_overrides
                            .get(&key)
                            .is_some_and(|ov| ov.token == plan.token)
                        {
                            let ov = book.pending_archive_overrides.remove(&key).unwrap();
                            if let Some(sessions) = book.catalogs.get_mut(&plan.host)
                                && let Some(existing) = sessions.iter_mut().find(|r| r.id == id)
                            {
                                existing.archived = ov.server_archived;
                            }
                            Some((
                                book.catalogs.get(&plan.host).cloned().unwrap_or_default(),
                                book.git_workspaces.get(&plan.host).cloned(),
                            ))
                        } else {
                            None
                        }
                    };
                    let mut restored_local_selection = false;
                    if let Some((updated_records, git_workspaces)) = rolled_back {
                        let update_rows = |s: &mut Snapshot| {
                            s.sessions = views_with_git(
                                &updated_records,
                                &s.agents,
                                s.session_sort,
                                git_workspaces.as_ref(),
                            );
                        };
                        let prev_session_id = plan
                            .prev_selected_key
                            .as_ref()
                            .map(|key| key.conversation.clone())
                            .filter(|sid| updated_records.iter().any(|r| &r.id == sid));
                        let commit = if plan.actually_switched_local {
                            core.commit_selection_if_generation(
                                expected_selection_gen,
                                plan.prev_selected_key.clone(),
                                Some(live::SelectedPersistence {
                                    host: plan.host.clone(),
                                    session_id: prev_session_id,
                                }),
                                |state, _applied| update_rows(&mut state.snapshot),
                            )
                        } else {
                            core.update(update_rows);
                            live::SelectionCommit {
                                applied: false,
                                book_dirty_seq: None,
                                commit_seq: None,
                            }
                        };
                        if commit.applied {
                            restored_local_selection = true;
                            if core.connection().is_ok()
                                && commit.commit_seq.is_some_and(|seq| {
                                    core.selection_commit_matches(expected_selection_gen, seq)
                                })
                            {
                                core.restart_history_source(core.generation.load(Ordering::SeqCst));
                            }
                        }
                        let seq = core.persister.mark_session_book_dirty();
                        let _ = core.flush_session_book_to(seq).await;
                    }
                    Ok(Err((AppError::from(error), restored_local_selection)))
                }
            }
        })
        .await;
        match outcome {
            Ok(inner) => inner,
            Err(error) => Err((error, false)),
        }
    }

    pub async fn archive_session(
        self: &Arc<Self>,
        id: String,
        archived: bool,
    ) -> Result<(), AppError> {
        let pre_gen = self.selection_generation.load(Ordering::SeqCst);
        let plan = self
            .begin_optimistic_archive(
                id.clone(),
                archived,
                OptimisticSelectionAction::AdvanceLocal {
                    expected_pre_gen: pre_gen,
                },
            )
            .await?;
        let expected_gen = plan.post_selection_gen;
        self.finish_optimistic_archive(plan, id, archived, expected_gen)
            .await
            .map_err(|(error, _)| error)
    }

    pub async fn archive_and_release_session(self: &Arc<Self>, id: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            let _session_guard = core.acquire_archive_session_lock(&c.host.id, &id).await;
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
                core.retire_session_chat_clients(&c.host.id, record).await;
                lock(&core.paused_processes).remove(&pane_key(&c.host.id, &record.terminal_id));
                core.persist_pauses()?;
            }
            core.apply_session_archive_with_agents(
                &c.host.id,
                &id,
                true,
                &catalog,
                &before,
                Some(agents),
            )?;
            Ok(())
        })
        .await
    }

    #[cfg(test)]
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
        let record_before = self.session_record(host, id);
        let (premise, selected) = {
            let state = lock(&self.state);
            let premise = live::SelectionPremise {
                intent_gen: self.selection_generation.load(Ordering::SeqCst),
                commit_seq: state.selection_commit_seq,
                selected: state.selected.clone(),
            };
            let selected = archived
                && record_before
                    .as_ref()
                    .is_some_and(|record| is_record_selected_in_state(&state, host, record));
            (premise, selected)
        };
        let catalog = self.install_catalog(host, catalog)?;
        if archived {
            self.clear_session_notices_sync(host, id)?;
        }
        let next = if selected {
            next_session(&before.sessions, id, &catalog.sessions, before.session_sort)
        } else {
            self.snapshot().selected_session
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
            let commit = self.commit_selection_if_premise(
                &premise,
                next.clone().map(|id| ConversationKey::new(host, id)),
                Some(live::SelectedPersistence {
                    host: host.to_owned(),
                    session_id: next,
                }),
                |state, _applied| update(&mut state.snapshot),
            );
            if commit.applied {
                self.persist_session_book()?;
            }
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

    pub(super) fn apply_session_deletion(
        &self,
        host: &str,
        id: &str,
        catalog: &Catalog,
        before: &Snapshot,
        agents: Vec<Agent>,
    ) -> Result<(), AppError> {
        let premise = self.selection_premise();
        self.apply_session_deletion_with_premise(host, id, catalog, before, agents, premise)
    }

    pub(super) fn apply_session_deletion_with_premise(
        &self,
        host: &str,
        id: &str,
        catalog: &Catalog,
        before: &Snapshot,
        agents: Vec<Agent>,
        premise: live::SelectionPremise,
    ) -> Result<(), AppError> {
        let key = ConversationKey::new(host, id);
        let selected = premise.selected.as_ref() == Some(&key);
        let catalog = self.install_catalog(host, catalog)?;
        self.clear_session_notices_sync(host, id)?;
        if catalog.sessions.iter().any(|record| record.id == id) {
            return Err(AppError::State(
                "the latest cached session catalog still lists the deleted session".into(),
            ));
        }
        let next = selected
            .then(|| next_session(&before.sessions, id, &catalog.sessions, before.session_sort))
            .flatten();
        let git_workspaces = lock(&self.session_book).git_workspaces.get(host).cloned();
        let mut persist_needed = false;
        if selected {
            let commit = self.commit_selection_if_premise(
                &premise,
                next.clone().map(|id| ConversationKey::new(host, id)),
                Some(live::SelectedPersistence {
                    host: host.to_owned(),
                    session_id: next,
                }),
                |state, applied| {
                    state.live.forget(&key);
                    state.pending_details.remove(id);
                    state.snapshot.sessions = views_with_git(
                        &catalog.sessions,
                        &agents,
                        state.snapshot.session_sort,
                        git_workspaces.as_ref(),
                    );
                    state.snapshot.agents = agents;
                    if applied {
                        state.snapshot.failure = None;
                    }
                },
            );
            persist_needed = commit.book_dirty_seq.is_some();
        } else {
            self.update_state(|state| {
                state.live.forget(&key);
                state.pending_details.remove(id);
                state.snapshot.sessions = views_with_git(
                    &catalog.sessions,
                    &agents,
                    state.snapshot.session_sort,
                    git_workspaces.as_ref(),
                );
                state.snapshot.agents = agents;
                // Strict lock order: AppCore.state -> session_book. Clear a stale remembered
                // selection pointing at the deleted session without clobbering newer selections.
                let mut book = lock(&self.session_book);
                if book.selected.get(host).and_then(|s| s.as_deref()) == Some(id) {
                    let replacement = state
                        .snapshot
                        .selected_session
                        .clone()
                        .filter(|sid| sid != id);
                    book.selected.insert(host.to_owned(), replacement);
                    let _ = self.persister.mark_session_book_dirty();
                    persist_needed = true;
                }
            });
        }
        if persist_needed {
            self.persist_session_book()?;
        }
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
        let intent_gen = self.bump_selection_generation();
        self.create_session_with_handoff_for_generation(
            provider, cwd, title, None, false, intent_gen,
        )
        .await
        .map(|_| ())
    }

    pub(super) async fn create_session_for_generation(
        self: &Arc<Self>,
        provider: String,
        cwd: String,
        title: String,
        intent_gen: u64,
    ) -> Result<(), AppError> {
        self.create_session_with_handoff_for_generation(
            provider, cwd, title, None, false, intent_gen,
        )
        .await
        .map(|_| ())
    }

    #[cfg(test)]
    pub(super) async fn create_session_with_handoff(
        self: &Arc<Self>,
        provider: String,
        cwd: String,
        title: String,
        handoff: Option<SessionHandoffOrigin>,
        activate: bool,
    ) -> Result<String, AppError> {
        let intent_gen = self.bump_selection_generation();
        self.create_session_with_handoff_for_generation(
            provider, cwd, title, handoff, activate, intent_gen,
        )
        .await
    }

    pub(super) async fn create_session_with_handoff_for_generation(
        self: &Arc<Self>,
        provider: String,
        cwd: String,
        title: String,
        handoff: Option<SessionHandoffOrigin>,
        activate: bool,
        intent_gen: u64,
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
                        core.finish_activated_session(&c, &id, opened, true, intent_gen)
                            .await?;
                        return Ok(id);
                    }
                    Err(error) => {
                        // Preserve legacy draft-row + FailureCode::AgentStart UX when the host
                        // created the draft record before session opening failed — without
                        // clobbering a newer user selection that arrived during creation.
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
                            let git_workspaces = lock(&core.session_book)
                                .git_workspaces
                                .get(&c.host.id)
                                .cloned();
                            let commit = core.commit_selection_if_generation(
                                intent_gen,
                                Some(ConversationKey::new(&c.host.id, &id)),
                                Some(live::SelectedPersistence {
                                    host: c.host.id.clone(),
                                    session_id: Some(id.clone()),
                                }),
                                |state, applied| {
                                    state.snapshot.sessions = views_with_git(
                                        &catalog.sessions,
                                        &state.snapshot.agents,
                                        state.snapshot.session_sort,
                                        git_workspaces.as_ref(),
                                    );
                                    if applied {
                                        state.snapshot.failure = Some(Failure {
                                            code: FailureCode::AgentStart,
                                            details: error.to_string(),
                                            username: c.host.username.clone(),
                                            trusted: String::new(),
                                            presented: String::new(),
                                        });
                                    }
                                },
                            );
                            if let Some(seq) = commit.book_dirty_seq {
                                let _ = core.flush_session_book_to(seq).await;
                            }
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
            let git_workspaces = lock(&core.session_book)
                .git_workspaces
                .get(&c.host.id)
                .cloned();
            let commit = core.commit_selection_if_generation(
                intent_gen,
                Some(ConversationKey::new(&c.host.id, &id)),
                Some(live::SelectedPersistence {
                    host: c.host.id.clone(),
                    session_id: Some(id.clone()),
                }),
                |state, applied| {
                    state.snapshot.sessions = views_with_git(
                        &catalog.sessions,
                        &state.snapshot.agents,
                        state.snapshot.session_sort,
                        git_workspaces.as_ref(),
                    );
                    if applied {
                        state.snapshot.failure = None;
                    }
                },
            );
            if let Some(seq) = commit.book_dirty_seq {
                core.flush_session_book_to(seq).await?;
            }
            if providers::managed(&provider) || activate {
                core.activate_session_for_generation(&c, &id, intent_gen)
                    .await?;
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
            self.save_preview(c, &id, &display, true, true).await?;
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

    #[test]
    fn archiving_unpromoted_live_pane_matches_record_and_switches_to_next_active_session() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let mut r1 = Record::draft("s1".into(), "codex".into(), "First".into(), None, 20);
        r1.terminal_id = "pane-term-1".into();
        r1.pane_id = "hc:pane-1".into();
        r1.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "11111111-1111-1111-1111-111111111111".into(),
        });
        let r2 = Record::draft("s2".into(), "codex".into(), "Second".into(), None, 10);
        let agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id": "pane-term-1",
            "agent": "codex",
            "agent_status": "idle",
            "workspace_id": "w",
            "tab_id": "t",
            "pane_id": "hc:pane-1",
            "revision": 1,
            "agent_session": {
                "source": "kite:codex",
                "agent": "codex",
                "kind": "id",
                "value": "11111111-1111-1111-1111-111111111111"
            }
        }))
        .unwrap();
        let initial = Catalog {
            revision: 1,
            now_ms: 1,
            sessions: vec![r1.clone(), r2.clone()],
        };
        core.install_catalog("host", &initial).unwrap();
        // Force an unpromoted live pane selection (selected_session == None, selected_agent == Some("pane-term-1"))
        // to simulate archiving before reconcile promotes the pane key to the record ID.
        {
            let mut state = lock(&core.state);
            state.snapshot.selected_host = Some("host".into());
            state.snapshot.agents = vec![agent.clone()];
            state.snapshot.sessions = views(
                &initial.sessions,
                &state.snapshot.agents,
                state.snapshot.session_sort,
            );
            state.selected = Some(ConversationKey::new("host", "pane-term-1"));
            state.snapshot.selected_session = None;
            state.snapshot.selected_agent = Some("pane-term-1".into());
            assert!(is_record_selected_in_state(&state, "host", &r1));
        }

        let before = core.snapshot();
        assert!(before.selected_session.is_none());
        assert_eq!(before.selected_agent.as_deref(), Some("pane-term-1"));

        let mut r1_archived = r1;
        r1_archived.archived = true;
        let updated = Catalog {
            revision: 2,
            now_ms: 2,
            sessions: vec![r1_archived, r2],
        };
        core.apply_session_archive("host", "s1", true, &updated, &before)
            .unwrap();
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some("s2"),
            "archiving a record bound to an unpromoted live pane must advance to s2"
        );
    }

    #[tokio::test]
    async fn external_catalog_archive_auto_advances_active_selection_but_keeps_explicitly_opened_archived_session()
     {
        let fixture = crate::core::recovery_tests::Fixture::new(false).await;
        let core = fixture.core.clone();
        core.connect("host".into()).await.unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while core.connection().is_err() {
            assert!(Instant::now() < deadline, "fixture never connected");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let r1 = Record::draft("a".repeat(32), "codex".into(), "First".into(), None, 20);
        let r2 = Record::draft("b".repeat(32), "codex".into(), "Second".into(), None, 10);
        let initial = Catalog {
            revision: 10,
            now_ms: 1,
            sessions: vec![r1.clone(), r2.clone()],
        };
        core.install_catalog("host", &initial).unwrap();
        core.select(Some(ConversationKey::new("host", &r1.id)), |s| {
            s.selected_host = Some("host".into());
            s.sessions = views(&initial.sessions, &s.agents, s.session_sort);
        });
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some(r1.id.as_str())
        );

        // External catalog-watch pushes `r1` transitioning `archived: false -> true`.
        let mut r1_archived = r1.clone();
        r1_archived.archived = true;
        let pushed_archive = Catalog {
            revision: 11,
            now_ms: 2,
            sessions: vec![r1_archived.clone(), r2.clone()],
        };
        let connection = core.connection().unwrap();
        let mut cache = CatalogCache::default();
        cache.use_pushed(pushed_archive);
        core.sync_sessions(
            &connection,
            &[],
            core.generation.load(Ordering::SeqCst),
            &mut cache,
        )
        .await
        .unwrap();
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some(r2.id.as_str()),
            "external archive (false -> true) must smoothly advance active selection to r2"
        );

        // Now user explicitly opens already-archived `r1` (from Archived filter view).
        core.open_session(r1.id.clone()).await.unwrap();
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some(r1.id.as_str())
        );

        // Another external catalog push arrives where `r1` is still archived (`true -> true`).
        let pushed_again = Catalog {
            revision: 12,
            now_ms: 3,
            sessions: vec![r1_archived, r2],
        };
        cache.use_pushed(pushed_again);
        core.sync_sessions(
            &connection,
            &[],
            core.generation.load(Ordering::SeqCst),
            &mut cache,
        )
        .await
        .unwrap();
        assert_eq!(
            core.snapshot().selected_session.as_deref(),
            Some(r1.id.as_str()),
            "user explicitly viewing an already-archived session must NOT be kicked out by sync_sessions"
        );
        fixture.stop().await;
    }

    #[tokio::test]
    async fn record_history_preview_refresh_preserves_recent_activity_sort_while_sent_prompt_advances_it()
     {
        use crate::LegacyImport;
        use kite_ssh::AuthRegistry;
        use kite_store::Host;
        use russh::{
            Channel, ChannelId,
            keys::PrivateKey,
            server::{self, Auth, Msg, Session as ServerSession},
        };
        use serde_json::{Value, json};
        use tokio::net::TcpListener;

        let older_id = "a".repeat(32);
        let newer_id = "b".repeat(32);
        let older_ms: i64 = 1_790_000_000_000;
        let newer_ms: i64 = 1_790_000_500_000;

        let mut older = Record::draft(
            older_id.clone(),
            "codex".into(),
            "Older session".into(),
            None,
            older_ms,
        );
        older.preview = "old prompt".into();
        older.automatic_title = false;
        older.terminal_id = "term-older".into();
        older.pane_id = "pane-older".into();
        older.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "11111111-1111-4111-8111-111111111111".into(),
        });

        let mut newer = Record::draft(
            newer_id.clone(),
            "codex".into(),
            "Newer session".into(),
            None,
            newer_ms,
        );
        newer.preview = "newer prompt".into();
        newer.automatic_title = false;

        let initial_catalog = Catalog {
            revision: 1,
            now_ms: newer_ms,
            sessions: vec![older.clone(), newer.clone()],
        };
        let catalog_state = Arc::new(Mutex::new(serde_json::to_value(&initial_catalog).unwrap()));
        let recorded_notes: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));

        struct KeySecrets {
            key: String,
        }
        impl SecretStorage for KeySecrets {
            fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
                Ok(Some(self.key.as_bytes().to_vec()))
            }
            fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
                Ok(())
            }
        }

        struct NotePeer {
            catalog: Arc<Mutex<Value>>,
            notes: Arc<Mutex<Vec<Value>>>,
            pending: BTreeMap<ChannelId, (String, Vec<u8>)>,
        }
        fn reply_exec(
            session: &mut ServerSession,
            channel: ChannelId,
            body: Vec<u8>,
        ) -> Result<(), russh::Error> {
            session.data(channel, body)?;
            session.exit_status_request(channel, 0)?;
            session.eof(channel)?;
            session.close(channel)
        }
        impl server::Handler for NotePeer {
            type Error = russh::Error;
            async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
                Ok(Auth::Accept)
            }
            async fn auth_publickey(
                &mut self,
                _: &str,
                _: russh::server::VerifiedPublicKey<'_>,
            ) -> Result<Auth, Self::Error> {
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
                command: &[u8],
                session: &mut ServerSession,
            ) -> Result<(), Self::Error> {
                let cmd = String::from_utf8_lossy(command).to_string();
                session.channel_success(channel)?;
                if cmd.contains("catalog-note") {
                    self.pending.insert(channel, (cmd, Vec::new()));
                    return Ok(());
                }
                if cmd.ends_with("api-version") {
                    return reply_exec(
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
                if cmd.contains("catalog-read") {
                    use std::io::Write as _;
                    let cat = lock(&self.catalog).clone();
                    let body = format!("{cat}\n");
                    let stamp = "a".repeat(64);
                    let mut out =
                        format!("kite-catalog-v1\n{stamp}\n{}\n", cat["now_ms"]).into_bytes();
                    let mut gz =
                        flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                    gz.write_all(body.as_bytes()).unwrap();
                    out.extend_from_slice(&gz.finish().unwrap());
                    return reply_exec(session, channel, out);
                }
                if cmd.contains("harness-scan") {
                    return reply_exec(
                        session,
                        channel,
                        json!({"providers": [], "agents": []})
                            .to_string()
                            .into_bytes(),
                    );
                }
                if cmd.contains("notifications") {
                    return reply_exec(
                        session,
                        channel,
                        json!({"node_id":"node","cursor":"node:0","reset":false,"more":false,"events":[]})
                            .to_string()
                            .into_bytes(),
                    );
                }
                if cmd.contains("catalog-watch") {
                    use std::io::Write as _;
                    let cat = lock(&self.catalog).clone();
                    let frame = json!({
                        "stamp": "b".repeat(64),
                        "revision": cat["revision"],
                        "now_ms": cat["now_ms"],
                        "changed": cat["sessions"],
                    });
                    let mut gz =
                        flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                    gz.write_all(frame.to_string().as_bytes()).unwrap();
                    let bytes = gz.finish().unwrap();
                    let mut wire = (bytes.len() as u32).to_be_bytes().to_vec();
                    wire.extend_from_slice(&bytes);
                    session.data(channel, wire)?;
                    return Ok(());
                }
                reply_exec(session, channel, b"{}".to_vec())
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
                let cmd = cmd.clone();
                self.pending.remove(&channel);
                lock(&self.notes).push(req.clone());
                assert!(
                    req["activity"].is_boolean(),
                    "catalog-note must send explicit boolean activity: {req}"
                );
                let mut cat = lock(&self.catalog);
                let next_rev = cat["revision"].as_u64().unwrap_or(1) + 1;
                let updated = cat["sessions"]
                    .as_array_mut()
                    .and_then(|rows| {
                        rows.iter_mut()
                            .find(|r| r["id"].as_str().is_some_and(|id| cmd.contains(id)))
                    })
                    .map(|row| {
                        if let Some(p) = req["preview"].as_str() {
                            row["preview"] = json!(p);
                        }
                        if req["activity"].as_bool() == Some(true) {
                            let prev = row["updated_ms"].as_i64().unwrap_or(0);
                            let now_val = now_ms();
                            row["updated_ms"] = json!(prev.max(now_val));
                        }
                        row.clone()
                    });
                let Some(record) = updated else {
                    return reply_exec(session, channel, b"null".to_vec());
                };
                cat["revision"] = json!(next_rev);
                reply_exec(
                    session,
                    channel,
                    json!({"record": record, "revision": next_rev})
                        .to_string()
                        .into_bytes(),
                )
            }
        }

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let host_keypair = kite_ssh::generate_ed25519("note-host").unwrap();
        let server_key = PrivateKey::from_openssh(&host_keypair.private_key_openssh).unwrap();
        let config = Arc::new(server::Config {
            keys: vec![server_key],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let cat_clone = catalog_state.clone();
        let notes_clone = recorded_notes.clone();
        let accept = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let handler = NotePeer {
                    catalog: cat_clone.clone(),
                    notes: notes_clone.clone(),
                    pending: BTreeMap::new(),
                };
                let cfg = config.clone();
                tokio::spawn(async move {
                    let _ = server::run_stream(cfg, stream, handler).await;
                });
            }
        });

        let dir = tempfile::tempdir().unwrap();
        let client_key = kite_ssh::generate_ed25519("note-client").unwrap();
        let core = AppCore::with_auth(
            Arc::new(KeySecrets {
                key: client_key.private_key_openssh,
            }),
            Arc::new(Silent),
            AuthRegistry::loopback_for_test(),
        );
        core.initialize(
            dir.path().to_path_buf(),
            "note-client".into(),
            LegacyImport {
                source: "note".into(),
                host: Some(Host {
                    id: "host".into(),
                    host: "127.0.0.1".into(),
                    port,
                    username: "tester".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                }),
                trusted_keys: vec![(format!("127.0.0.1:{port}"), host_keypair.public_key_openssh)],
            },
        )
        .await
        .unwrap();
        core.connect("host".into()).await.unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while core.connection().is_err() || core.snapshot().sessions.len() < 2 {
            assert!(
                Instant::now() < deadline,
                "note fixture never connected and published initial catalog"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let c = core.connection().unwrap();

        core.set_session_sort(SessionSort::RecentActivity)
            .await
            .unwrap();
        let initial_order: Vec<String> = core
            .snapshot()
            .sessions
            .iter()
            .map(|s| s.id.clone())
            .collect();
        assert_eq!(initial_order, vec![newer_id.clone(), older_id.clone()]);

        // 1. Opening/refreshing older session history updates its preview via record_history -> save_preview(activity=false),
        //    which MUST NOT bump updated_ms or reorder it ahead of newer_id.
        let older_key = ConversationKey::new("host", &older_id);
        let refreshed_item = Arc::new(kite_agent::Item::new(
            "msg-reply-1".into(),
            kite_agent::Role::Assistant,
            vec![kite_agent::Block::Text(
                "assistant reply seen later when viewing history".into(),
            )],
        ));
        core.select(Some(older_key.clone()), |_| {});
        core.update_live(&older_key, |live| {
            live.base_conversation = Arc::new(vec![refreshed_item]);
            live.available = true;
        });
        core.record_history(&c, &older_key).await.unwrap();

        {
            let sent_notes = lock(&recorded_notes);
            assert_eq!(sent_notes.len(), 1);
            assert_eq!(sent_notes[0]["activity"], json!(false));
        }

        let after_view = core.snapshot();
        let viewed_older = after_view
            .sessions
            .iter()
            .find(|s| s.id == older_id)
            .unwrap();
        assert_eq!(
            viewed_older.preview,
            "assistant reply seen later when viewing history"
        );
        assert_eq!(
            viewed_older.updated_ms, older_ms,
            "opening/refreshing history must never replace updated_ms with view time"
        );
        let order_after_view: Vec<String> =
            after_view.sessions.iter().map(|s| s.id.clone()).collect();
        assert_eq!(order_after_view, vec![newer_id.clone(), older_id.clone()]);

        // 2. Sending a genuine new prompt via note_sent_prompt -> save_preview(activity=true)
        //    MUST advance updated_ms and move older_id to the top of RecentActivity.
        let agent = Agent {
            terminal_id: "term-older".into(),
            pane_id: "pane-older".into(),
            workspace_id: String::new(),
            tab_id: String::new(),
            name: None,
            title: None,
            agent: Some("codex".into()),
            cwd: None,
            agent_status: "idle".into(),
            revision: 0,
            launch_pending: false,
            interactive_ready: true,
            state_change_seq: 0,
            agent_session: older.reference.clone(),
            subagents: None,
            subagents_error: false,
        };
        let sent_item = kite_agent::Item::new(
            "msg-user-2".into(),
            kite_agent::Role::User,
            vec![kite_agent::Block::Text("genuine follow-up prompt".into())],
        );
        core.note_sent_prompt(&c, &agent, &sent_item).await.unwrap();

        {
            let sent_notes = lock(&recorded_notes);
            assert!(sent_notes.len() >= 2);
            assert_eq!(sent_notes[1]["activity"], json!(true));
        }

        let after_send = core.snapshot();
        let sent_older = after_send
            .sessions
            .iter()
            .find(|s| s.id == older_id)
            .unwrap();
        assert_eq!(sent_older.preview, "genuine follow-up prompt");
        assert!(
            sent_older.updated_ms > newer_ms,
            "genuine new prompt must advance updated_ms past newer_ms"
        );
        let order_after_send: Vec<String> =
            after_send.sessions.iter().map(|s| s.id.clone()).collect();
        assert_eq!(order_after_send, vec![older_id, newer_id]);

        core.disconnect().await.unwrap();
        accept.abort();
    }
}
