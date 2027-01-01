//! One conversation's runtime (RFC 0027). Switching conversations changes which
//! object the snapshot projects; nothing is cleared field by field.
use super::*;
use kite_agent::interaction::RuntimeState;
use sessions::CachedConversation;
use std::collections::VecDeque;

/// Conversations kept live at once, matching the in-memory transcript cache.
const LIVE_LIMIT: usize = 4;

/// The pane currently serving a conversation.
#[derive(Clone, Debug)]
pub(super) struct AgentBinding {
    pub(super) terminal: String,
    /// The pane's current lookup key; it changes when the pane learns its thread.
    pub(super) key: AgentKey,
    /// The last thread the pane reported.
    thread: Option<String>,
    /// A known pane can briefly stop reporting its thread. Retain its runtime,
    /// but do not send input or refresh it from that unconfirmed observation.
    pub(super) confirmed: bool,
}
impl AgentBinding {
    pub(super) fn new(host: &str, agent: &Agent) -> Self {
        Self {
            terminal: agent.terminal_id.clone(),
            key: AgentKey::new(host, agent),
            thread: agent
                .agent_session
                .as_ref()
                .map(ConversationKey::history_key),
            confirmed: true,
        }
    }
    /// A pane that learns or briefly loses its thread is still the same agent; only
    /// another terminal or a different thread replaces it.
    fn same_agent(&self, next: &Self) -> bool {
        self.terminal == next.terminal
            && (self.thread.is_none() || next.thread.is_none() || self.thread == next.thread)
    }
    fn follow(&mut self, next: Self) {
        self.key = next.key;
        self.confirmed = next.confirmed;
        if next.thread.is_some() {
            self.thread = next.thread;
        }
    }
}

pub(super) struct PendingItem {
    pub(super) item: Item,
    pub(super) previous: BTreeSet<String>,
    pub(super) receipt: Option<ItemRef>,
    /// Earliest covered byte offset at send time; older `Before` backfill pages
    /// below this offset predate the send and must never match as its echo (B-C12).
    pub(super) staged_min_offset: Option<u64>,
}
impl PendingItem {
    pub(super) fn new(item: Item, previous: BTreeSet<String>) -> Self {
        Self {
            item,
            previous,
            receipt: None,
            staged_min_offset: None,
        }
    }
}

pub(super) struct LiveSession {
    pub(super) agent: Option<AgentBinding>,
    /// The pane `session-open` returned for this conversation, until it reports a thread.
    pub(super) launching: Option<String>,
    pub(super) history: Option<Arc<history::History>>,
    /// A disconnected source can revalidate this page before using its controls.
    pub(super) history_resume: Option<Arc<history::History>>,
    pub(super) history_notice: Option<Arc<history::HistoryNotice>>,
    pub(super) transcript: conversation::Transcript,
    pub(super) sync_job: Option<JoinHandle<()>>,
    pub(super) source_job: Option<JoinHandle<()>>,
    pub(super) runtime_job: Option<JoinHandle<()>>,
    pub(super) runtime_client_id: Option<u64>,
    pub(super) history_wake: Arc<Notify>,
    pub(super) pending: Vec<PendingItem>,
    /// One ID per acknowledged input in this live conversation. History
    /// windows and the 32 retained display rows can both discard its body.
    pub(super) consumed_echo_ids: BTreeSet<String>,
    /// One anonymous persisted history ID per retired streamed reply so a single
    /// anonymous record can never retire or hide two duplicate-text replies (B-5).
    pub(super) consumed_stream_echo_ids: BTreeSet<String>,
    pub(super) streamed: Vec<kite_agent::interaction::StreamedMessage>,
    /// Last live message already seen in history, even if a later page omits it.
    pub(super) streamed_through: Option<String>,
    /// Preserve completed streamed items across `bind(None)` until one post-unbind history sync lands (B-C11).
    pub(super) clear_streamed_after_sync: bool,
    pub(super) composer: Composer,
    pub(super) approval: Option<Approval>,
    pub(super) question: Option<QuestionPrompt>,
    pub(super) response_activity: ResponseActivity,
    pub(super) active_tool: Option<kite_agent::ToolActivity>,
    pub(super) turn_intent: Option<String>,
    pub(super) agent_pause: AgentPause,
    pub(super) agent_output: String,
    pub(super) base_conversation: SharedItems,
    pub(super) conversation: SharedItems,
    pub(super) journal: Arc<VecDeque<ConversationEdit>>,
    pub(super) revision: u64,
    pub(super) available: bool,
    pub(super) history_status: HistoryStatus,
    viewed: u64,
}
/// Retain unconfirmed streamed items against `persisted` using one-shot consumption
/// shared via `consumed_stream_echo_ids`: reserve every persisted record matching any
/// preserved OR incoming (`reserved_ids`) exact ID first, then retire exact ID matches
/// (keeping longer incomplete prefixes), then unclaimed tail content-fingerprint matches
/// so a single persisted record can retire or hide at most one streamed reply across
/// retire/rebuild/route/direct runtime publishes (B-5).
pub(super) fn retire_confirmed_streamed(
    streamed: &mut Vec<kite_agent::interaction::StreamedMessage>,
    persisted: &[ItemRef],
    consumed_stream_echo_ids: &mut BTreeSet<String>,
    reserved_ids: &std::collections::HashSet<&str>,
) {
    let tail_start = persisted
        .iter()
        .rposition(|m| m.role == Role::User && m.question_replies().next().is_none())
        .map(|i| i + 1)
        .unwrap_or_else(|| persisted.len().saturating_sub(16));
    let incoming_ids: std::collections::HashSet<&str> =
        streamed.iter().map(|s| s.id.as_str()).collect();
    let mut claimed: std::collections::HashSet<usize> = std::collections::HashSet::new();
    let mut keep = vec![true; streamed.len()];

    // Pass 0: reserve every persisted record whose ID belongs to either `streamed` (including
    // active items) or the complete incoming runtime set (`reserved_ids`) before any
    // fingerprint fallback runs (B-5).
    for (pos, m) in persisted.iter().enumerate() {
        if reserved_ids.contains(m.id.as_str()) || incoming_ids.contains(m.id.as_str()) {
            claimed.insert(pos);
        }
    }

    // Pass 1: never retire actively streaming items; exact ID matches claim their persisted item exclusively.
    for (idx, s) in streamed.iter().enumerate() {
        if s.active {
            continue;
        }
        if s.text.trim().is_empty() {
            keep[idx] = false;
            continue;
        }
        if let Some((pos, m)) = persisted
            .iter()
            .enumerate()
            .rev()
            .find(|(_, m)| m.id == s.id)
        {
            claimed.insert(pos);
            let still_unconfirmed = !kite_agent::interaction::persisted_dominates_live(m, s);
            keep[idx] = still_unconfirmed;
            // Once an exact-ID persisted record retires a streamed reply, mark that ID consumed
            // so it can never also match/hide a distinct same-text reply via fingerprint fallback (B-5).
            if !still_unconfirmed {
                consumed_stream_echo_ids.insert(m.id.clone());
            }
        }
    }

    // Pass 2: unmatched items may consume at most one unclaimed, previously unconsumed tail match.
    for (idx, s) in streamed.iter().enumerate() {
        if !keep[idx] || s.active {
            continue;
        }
        if persisted.iter().any(|m| m.id == s.id) {
            continue;
        }
        let s_fp = kite_agent::fingerprint(s.text.trim());
        if let Some((pos, m)) = persisted
            .iter()
            .enumerate()
            .skip(tail_start)
            .find(|(pos, m)| {
                !claimed.contains(pos)
                    && !consumed_stream_echo_ids.contains(&m.id)
                    && !incoming_ids.contains(m.id.as_str())
                    && !reserved_ids.contains(m.id.as_str())
                    && m.role == Role::Assistant
                    && m.intermediate == s.intermediate
                    && kite_agent::fingerprint(m.text().trim()) == s_fp
            })
        {
            claimed.insert(pos);
            consumed_stream_echo_ids.insert(m.id.clone());
            keep[idx] = false;
        }
    }

    let mut i = 0usize;
    streamed.retain(|_| {
        let k = keep[i];
        i += 1;
        k
    });
}

impl LiveSession {
    fn new(revision: u64, seed: Option<CachedConversation>) -> Self {
        let (conversation, available) = seed
            .map(|cache| (cache.messages, cache.available))
            .unwrap_or_default();
        Self {
            agent: None,
            launching: None,
            history: None,
            history_resume: None,
            history_notice: None,
            transcript: conversation::Transcript::default(),
            sync_job: None,
            source_job: None,
            runtime_job: None,
            runtime_client_id: None,
            history_wake: Arc::new(Notify::new()),
            pending: Vec::new(),
            consumed_echo_ids: BTreeSet::new(),
            consumed_stream_echo_ids: BTreeSet::new(),
            streamed: Vec::new(),
            streamed_through: None,
            clear_streamed_after_sync: false,
            composer: Composer::default(),
            approval: None,
            question: None,
            response_activity: ResponseActivity::Idle,
            active_tool: None,
            turn_intent: None,
            agent_pause: AgentPause::Running,
            agent_output: String::new(),
            base_conversation: conversation.clone(),
            conversation,
            journal: Arc::new(VecDeque::new()),
            revision,
            available,
            history_status: HistoryStatus::default(),
            viewed: 0,
        }
    }
    /// A request that only this conversation can show keeps it out of eviction.
    fn needs_attention(&self) -> bool {
        self.approval.is_some() || self.question.is_some()
    }
    pub(super) fn active_agent(&self) -> Option<&AgentBinding> {
        self.agent.as_ref().filter(|agent| agent.confirmed)
    }
    fn cancel_page(&mut self) {
        if let Some(job) = self.sync_job.take() {
            job.abort();
            self.transcript.cancel_sync();
            self.history_status = self.transcript.status();
        }
    }
    fn cancel_sync(&mut self) {
        if let Some(job) = self.sync_job.take() {
            job.abort();
        }
        self.cancel_history_source();
        if let Some(job) = self.runtime_job.take() {
            job.abort();
        }
        self.runtime_client_id = None;
        self.transcript.cancel_sync();
        // A renamed backfill has a new owner key, even when its last page is unchanged.
        self.history_status = self.transcript.status();
    }
    fn cancel_history_source(&mut self) {
        self.history_notice = None;
        if let Some(job) = self.source_job.take() {
            job.abort();
        }
    }
    /// Catalog discovery and notification routing can both open the saved key.
    /// Keep its cache and pending receipts when adopting the pane's whole runtime.
    fn absorb(&mut self, saved: &mut Self) {
        let mut merged = saved.base_conversation.as_ref().clone();
        let mut positions: BTreeMap<_, _> = merged
            .iter()
            .enumerate()
            .map(|(i, item)| (item.id.clone(), i))
            .collect();
        for incoming in self.base_conversation.iter() {
            if let Some(&i) = positions.get(&incoming.id) {
                if merged[i] != *incoming {
                    merged[i] = Arc::new(history::merge_item(&merged[i], incoming));
                }
            } else {
                positions.insert(incoming.id.clone(), merged.len());
                merged.push(incoming.clone());
            }
        }
        self.consumed_echo_ids.append(&mut saved.consumed_echo_ids);
        self.consumed_stream_echo_ids
            .append(&mut saved.consumed_stream_echo_ids);
        for pending in std::mem::take(&mut saved.pending) {
            self.stage_pending(pending);
        }
        if self.streamed.is_empty() && !saved.streamed.is_empty() {
            self.streamed = std::mem::take(&mut saved.streamed);
            self.streamed_through = saved.streamed_through.take();
        }
        if !self.composer.ready && saved.composer.ready {
            self.composer = saved.composer.clone();
        }
        if self.approval.is_none() {
            self.approval = saved.approval.take();
        }
        if self.question.is_none() {
            self.question = saved.question.take();
        }
        self.viewed = self.viewed.max(saved.viewed);
        self.revision = self.revision.max(saved.revision);
        self.history = None;
        self.history_resume = None;
        self.history_notice = None;
        self.transcript = conversation::Transcript::default();
        self.history_status = HistoryStatus::default();
        self.publish_conversation(merged, self.available || saved.available);
    }
    /// Returns whether the serving agent changed, which starts it from an empty runtime.
    fn rebind(
        &mut self,
        next: Option<AgentBinding>,
        paused_token: impl FnOnce(&AgentBinding) -> bool,
    ) -> bool {
        match (&mut self.agent, next) {
            (None, None) => false,
            (Some(current), Some(next)) if current.same_agent(&next) => {
                let changed = current.confirmed != next.confirmed;
                current.follow(next);
                changed
            }
            (_, next) => {
                let token = next.as_ref().is_some_and(paused_token);
                self.bind(next, token);
                true
            }
        }
    }
    /// What an agent left behind does not apply to the one serving the conversation next.
    pub(super) fn bind(&mut self, agent: Option<AgentBinding>, paused_token: bool) {
        if let Some(job) = self.runtime_job.take() {
            job.abort();
        }
        self.runtime_client_id = None;
        self.history_notice = None;
        let unbinding = agent.is_none();
        let switching_thread = match (self.agent.as_ref(), agent.as_ref()) {
            (Some(old), Some(new)) => {
                old.thread.is_some() && new.thread.is_some() && old.thread != new.thread
            }
            _ => false,
        };
        self.agent = agent;
        self.composer = Composer::default();
        self.approval = None;
        self.question = None;
        self.set_response_activity(ResponseActivity::Idle);
        self.active_tool = None;
        self.turn_intent = None;
        self.agent_output.clear();
        self.agent_pause = if paused_token {
            AgentPause::Unknown
        } else {
            AgentPause::Running
        };
        if unbinding {
            // Wake persisted history and preserve completed streamed items through
            // post-unbind syncs until persisted history confirms each item (B-C11/B-5).
            self.history_wake.notify_one();
        }
        if switching_thread {
            self.clear_streamed_after_sync = false;
            self.consumed_stream_echo_ids.clear();
            if !self.streamed.is_empty() {
                self.streamed.clear();
                self.streamed_through = None;
                self.rebuild_conversation(self.available);
            }
        } else if !self.streamed.is_empty() {
            for message in &mut self.streamed {
                message.active = false;
            }
            self.streamed.retain(|m| !m.text.trim().is_empty());
            if self.streamed.is_empty() {
                self.streamed_through = None;
                self.clear_streamed_after_sync = false;
            } else {
                self.clear_streamed_after_sync = true;
            }
            self.rebuild_conversation(self.available);
        } else {
            self.clear_streamed_after_sync = false;
        }
    }
    /// Single publication boundary for every runtime snapshot (`route`, poll refresh,
    /// watcher install, and interrupt) so preserved unconfirmed streamed items, exact-ID
    /// reservations, and authoritative-replace flags are always merged identically (B-5/B-8).
    pub(super) fn merge_runtime_stream(&mut self, runtime: &RuntimeState) {
        let incoming = runtime.streamed_messages();
        if self.clear_streamed_after_sync && !self.streamed.is_empty() {
            if incoming.is_empty() {
                // Preserve unconfirmed streamed items across rebind/reconnect/empty fresh runtime
                // until either persisted history confirms them or the runtime emits new output (B-5).
                return;
            }
            let incoming_ids: std::collections::HashSet<&str> =
                incoming.iter().map(|m| m.id.as_str()).collect();
            let mut preserved: Vec<_> = self
                .streamed
                .iter()
                .filter(|m| !m.active && !incoming_ids.contains(m.id.as_str()))
                .cloned()
                .collect();
            retire_confirmed_streamed(
                &mut preserved,
                self.base_conversation.as_ref(),
                &mut self.consumed_stream_echo_ids,
                &incoming_ids,
            );
            if !preserved.is_empty() {
                // Reassemble in original causal order: replace items already tracked in
                // `self.streamed` in place, keep unretired `preserved` items at their slot,
                // put brand-new already-persisted incoming echoes ahead of unpersisted
                // preserved items (so `confirmed` cannot sweep past `dup-2`), and append
                // truly new unpersisted incoming messages at the tail (B-5).
                let mut preserved_by_id: std::collections::HashMap<_, _> =
                    preserved.into_iter().map(|m| (m.id.clone(), m)).collect();
                let mut incoming_by_id: std::collections::HashMap<_, _> =
                    incoming.iter().map(|m| (m.id.clone(), m.clone())).collect();
                let mut merged = Vec::with_capacity(self.streamed.len() + incoming.len());
                let mut emitted = std::collections::HashSet::new();
                for old in &self.streamed {
                    if let Some(next) = incoming_by_id.remove(&old.id) {
                        emitted.insert(next.id.clone());
                        merged.push(next);
                    } else if let Some(kept) = preserved_by_id.remove(&old.id) {
                        emitted.insert(kept.id.clone());
                        merged.push(kept);
                    }
                }
                let mut new_persisted = Vec::new();
                let mut new_live = Vec::new();
                for next in incoming {
                    if emitted.contains(&next.id) {
                        continue;
                    }
                    if self.base_conversation.iter().any(|m| m.id == next.id) {
                        new_persisted.push(next);
                    } else {
                        new_live.push(next);
                    }
                }
                if !new_persisted.is_empty() {
                    new_persisted.extend(merged);
                    merged = new_persisted;
                }
                merged.extend(new_live);
                self.clear_streamed_after_sync = true;
                self.apply_streamed(merged);
                return;
            }
        }
        self.clear_streamed_after_sync = false;
        self.apply_streamed(incoming);
    }
    pub(super) fn route(&mut self, runtime: &RuntimeState) {
        self.approval = runtime.approval();
        self.question = runtime.question();
        if self.question.is_some() {
            self.approval = None;
        }
        self.apply_response(runtime);
        self.merge_runtime_stream(runtime);
    }
    pub(super) fn apply_response(&mut self, runtime: &RuntimeState) {
        self.set_response_activity(runtime.phase());
        self.active_tool = runtime.active_tool();
        self.turn_intent = runtime.turn_intent();
        self.composer.failure_item_id = runtime.failure_item_id().map(str::to_owned);
        if self.response_activity == ResponseActivity::Failed {
            self.composer.details = runtime.error.clone().unwrap_or_default();
        }
    }
    pub(super) fn set_response_activity(&mut self, phase: ResponseActivity) {
        let was_history_active = history_turn_active(self.response_activity);
        let now_history_active = history_turn_active(phase);
        let was_tool_active = tool_turn_active(self.response_activity);
        let now_tool_active = tool_turn_active(phase);
        if self.source_job.is_some()
            && !was_history_active
            && now_history_active
            && !self.observes_persisted_history()
        {
            self.history_wake.notify_one();
        }
        self.response_activity = phase;
        // When a turn ends while incomplete tool calls remain in the transcript,
        // emit a targeted edit so clients re-project `ToolPhase::Running -> Interrupted`.
        if was_tool_active != now_tool_active
            && let Some(first) = self
                .conversation
                .iter()
                .position(|item| item.tool().is_some_and(|t| !t.complete && !t.failed))
            && let Some(last) = self
                .conversation
                .iter()
                .rposition(|item| item.tool().is_some_and(|t| !t.complete && !t.failed))
        {
            let slice = self.conversation[first..=last].to_vec();
            self.revision = self.revision.wrapping_add(1);
            let edit = ConversationEdit {
                revision: self.revision,
                at: first,
                remove: slice.len(),
                items: slice,
            };
            let journal = Arc::make_mut(&mut self.journal);
            journal.push_back(edit);
            while journal.len() > 1 && journal.len() > 128 {
                journal.pop_front();
            }
        }
    }

    pub(super) fn observes_persisted_history(&self) -> bool {
        !self.history_status.failed
            && !self.history_status.waiting
            && self
                .history
                .as_ref()
                .is_some_and(|history| history.available)
            && self.history_notice.as_ref().is_some_and(|notice| {
                self.active_agent()
                    .and_then(|agent| agent.thread.as_ref())
                    .is_some_and(|key| key == &history::key(&notice.reference))
            })
    }

    fn suspend_history(&mut self) {
        self.history_notice = None;
        if let Some(history) = self.history.take() {
            self.history_resume = Some(history);
        }
    }
}

fn history_turn_active(phase: ResponseActivity) -> bool {
    matches!(
        phase,
        ResponseActivity::Sending
            | ResponseActivity::Thinking
            | ResponseActivity::Tool
            | ResponseActivity::Responding
    )
}

pub(super) fn tool_turn_active(phase: ResponseActivity) -> bool {
    matches!(
        phase,
        ResponseActivity::Sending
            | ResponseActivity::Thinking
            | ResponseActivity::Tool
            | ResponseActivity::Responding
            | ResponseActivity::Waiting
    )
}

impl Drop for LiveSession {
    fn drop(&mut self) {
        if let Some(job) = self.sync_job.take() {
            job.abort();
        }
        self.cancel_history_source();
        if let Some(job) = self.runtime_job.take() {
            job.abort();
        }
    }
}

#[derive(Default)]
pub(super) struct LiveSessions {
    sessions: BTreeMap<ConversationKey, LiveSession>,
    clock: u64,
    /// A reopened conversation restarts above every revision native may hold for it.
    revision_floor: u64,
}
impl LiveSessions {
    pub(super) fn forget(&mut self, key: &ConversationKey) {
        if let Some(live) = self.sessions.remove(key) {
            self.revision_floor = self.revision_floor.max(live.revision);
        }
    }
    pub(super) fn suspend_sync(&mut self) {
        for live in self.sessions.values_mut() {
            live.cancel_sync();
            live.composer.ready = false;
            live.approval = None;
            live.question = None;
        }
    }
    pub(super) fn reset_sync_for_reconnect(&mut self) {
        for live in self.sessions.values_mut() {
            live.transcript.reset_retry();
            live.suspend_history();
            live.history_status.failed = false;
            live.history_status.details.clear();
        }
    }
    pub(super) fn get(&self, key: &ConversationKey) -> Option<&LiveSession> {
        self.sessions.get(key)
    }
    pub(super) fn get_mut(&mut self, key: &ConversationKey) -> Option<&mut LiveSession> {
        self.sessions.get_mut(key)
    }
    pub(super) fn bound_to(&self, host: &str, terminal: &str) -> Option<ConversationKey> {
        self.sessions
            .iter()
            .find(|(key, live)| {
                key.host == host && live.agent.as_ref().is_some_and(|a| a.terminal == terminal)
            })
            .map(|(key, _)| key.clone())
    }
    /// A terminal key is provisional. Once the current source matches a catalog
    /// record, move the object and selection together under the publication lock.
    fn promote(
        &mut self,
        book: &SessionBook,
        host: Option<&str>,
        agents: &[Agent],
        selected: &mut Option<ConversationKey>,
    ) -> bool {
        let moves: Vec<_> = self
            .sessions
            .iter()
            .filter_map(|(key, live)| {
                if Some(key.host.as_str()) != host || sessions::saved_record(key, book).is_some() {
                    return None;
                }
                let bound = live.agent.as_ref()?;
                if key.conversation != bound.terminal {
                    return None;
                }
                let agent = agents
                    .iter()
                    .find(|agent| agent.terminal_id == bound.terminal)?;
                if !bound.same_agent(&AgentBinding::new(&key.host, agent)) {
                    return None;
                }
                let saved = sessions::record_for_agent(&key.host, book, agent)?;
                Some((key.clone(), ConversationKey::new(&key.host, &saved.id)))
            })
            .collect();
        let mut changed = false;
        for (from, to) in moves {
            let Some(mut live) = self.sessions.remove(&from) else {
                continue;
            };
            live.cancel_sync();
            if let Some(mut saved) = self.sessions.remove(&to) {
                live.absorb(&mut saved);
            } else if let Some(cache) = book.histories.get(&to.cache_key()) {
                live.absorb(&mut LiveSession::new(0, Some(cache.clone())));
            }
            self.revision_floor = self.revision_floor.max(live.revision);
            live.revision = self.revision_floor.wrapping_add(1);
            live.journal = Arc::new(VecDeque::new());
            if selected.as_ref() == Some(&from) {
                *selected = Some(to.clone());
                changed = true;
            }
            changed |= selected.as_ref() == Some(&to);
            self.sessions.insert(to, live);
        }
        changed
    }
    pub(super) fn open(
        &mut self,
        key: &ConversationKey,
        seed: Option<CachedConversation>,
    ) -> &mut LiveSession {
        let revision = self.revision_floor.wrapping_add(1);
        self.sessions
            .entry(key.clone())
            .or_insert_with(|| LiveSession::new(revision, seed))
    }
    /// Only a selection counts as viewing; routing keeps the eviction order.
    fn view(&mut self, key: &ConversationKey, seed: Option<CachedConversation>) {
        self.clock += 1;
        let clock = self.clock;
        self.open(key, seed).viewed = clock;
    }
    /// The least recently viewed sessions over the bound. The caller persists them
    /// before dropping them; when everything is protected the bound waits.
    fn evict(&mut self, selected: Option<&ConversationKey>) -> Vec<(ConversationKey, LiveSession)> {
        let mut evicted = Vec::new();
        while self.sessions.len() > LIVE_LIMIT {
            let Some(key) = self
                .sessions
                .iter()
                .filter(|(key, live)| Some(*key) != selected && !live.needs_attention())
                .min_by_key(|(_, live)| live.viewed)
                .map(|(key, _)| key.clone())
            else {
                break;
            };
            if let Some(live) = self.sessions.remove(&key) {
                self.revision_floor = self.revision_floor.max(live.revision);
                evicted.push((key, live));
            }
        }
        evicted
    }
    /// Transport teardown expires input authority, not a saved conversation's read model.
    pub(super) fn detach(
        &mut self,
        book: &sessions::SessionBook,
    ) -> Vec<(ConversationKey, LiveSession)> {
        let ephemeral: Vec<_> = self
            .sessions
            .keys()
            .filter(|key| sessions::saved_record(key, book).is_none())
            .cloned()
            .collect();
        let mut retired = Vec::new();
        for key in ephemeral {
            let live = self.sessions.remove(&key).unwrap();
            self.revision_floor = self.revision_floor.max(live.revision);
            retired.push((key, live));
        }
        for live in self.sessions.values_mut() {
            live.cancel_sync();
            live.transcript.reset_retry();
            live.suspend_history();
            live.history_status.failed = false;
            live.history_status.details.clear();
            live.launching = None;
            live.bind(None, false);
        }
        retired
    }

    /// Client destruction releases read models too; a transport retry uses `detach`.
    pub(super) fn drain(&mut self) -> Vec<(ConversationKey, LiveSession)> {
        let sessions = std::mem::take(&mut self.sessions);
        for live in sessions.values() {
            self.revision_floor = self.revision_floor.max(live.revision);
        }
        sessions.into_iter().collect()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct PendingActionDetail {
    pub(super) kind: InboxPendingActionKind,
    pub(super) summary: String,
    pub(super) key: String,
    pub(super) observed_ms: i64,
}

pub(super) fn sanitize_summary(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .collect();
    cleaned.trim().chars().take(240).collect()
}

pub(super) fn approval_summary(approval: &Approval) -> String {
    approval
        .command
        .as_deref()
        .or(approval.explanation.as_deref())
        .or(Some(approval.prompt.as_str()))
        .map(sanitize_summary)
        .filter(|s| !s.is_empty())
        .unwrap_or_default()
}

pub(super) fn question_summary(question: &QuestionPrompt) -> String {
    question
        .questions
        .first()
        .and_then(|field| {
            let text = sanitize_summary(&field.question);
            if !text.is_empty() {
                Some(text)
            } else {
                let header = sanitize_summary(&field.header);
                (!header.is_empty()).then_some(header)
            }
        })
        .unwrap_or_default()
}

fn live_now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

/// Everything one publication covers: the snapshot is only ever a projection of
/// the global fields plus the selected session.
#[derive(Default)]
pub(super) struct CoreState {
    pub(super) snapshot: Snapshot,
    pub(super) selected: Option<ConversationKey>,
    /// Monotonic sequence incremented under `AppCore.state` on every selection commit
    /// (including re-selecting the same key, detach/clear, and reconcile promotion),
    /// closing the same-generation OCC TOCTOU window for background/derived selectors.
    pub(super) selection_commit_seq: u64,
    pub(super) live: LiveSessions,
    pub(super) pending_details: BTreeMap<String, PendingActionDetail>,
}
impl CoreState {
    fn project_pending_actions(&mut self) {
        let s = &mut self.snapshot;
        if s.connection != ConnectionPhase::Connected {
            s.pending_actions.clear();
            s.pending_action_count = 0;
            return;
        }
        let Some(host_id) = s.selected_host.clone().filter(|id| !id.is_empty()) else {
            s.pending_actions.clear();
            s.pending_action_count = 0;
            return;
        };
        let host_label = s
            .machine
            .clone()
            .filter(|name| !name.trim().is_empty())
            .or_else(|| {
                s.hosts
                    .iter()
                    .find(|host| host.id == host_id)
                    .map(|host| host.host.clone())
                    .filter(|name| !name.trim().is_empty())
            })
            .unwrap_or_else(|| host_id.clone());
        let mut actions = Vec::new();
        // Only live sessions with a request can contribute to the fallback.
        // Index that bounded set instead of allocating keys for every saved row
        // on every streaming update.
        let mut remaining: BTreeMap<_, _> = self
            .live
            .sessions
            .iter()
            .filter(|(key, live)| {
                key.host == host_id && (live.approval.is_some() || live.question.is_some())
            })
            .map(|(key, live)| (key.conversation.as_str(), (key, live)))
            .collect();
        for session in &s.sessions {
            // Consume catalog entries before filtering so a hidden child cannot
            // come back through the live-only fallback.
            let live_session = remaining.remove(session.id.as_str()).map(|(_, live)| live);
            if session.archived
                || session.delegated_child
                || (live_session.is_none()
                    && !matches!(session.status.as_str(), "question" | "blocked"))
            {
                continue;
            }
            let detail = self.pending_details.get(&session.id);
            let resolved = if let Some(question) = live_session.and_then(|l| l.question.as_ref()) {
                Some((
                    InboxPendingActionKind::Question,
                    question_summary(question),
                    detail
                        .filter(|d| d.kind == InboxPendingActionKind::Question)
                        .map(|d| d.observed_ms),
                ))
            } else if let Some(approval) = live_session.and_then(|l| l.approval.as_ref()) {
                Some((
                    InboxPendingActionKind::Approval,
                    approval_summary(approval),
                    detail
                        .filter(|d| d.kind == InboxPendingActionKind::Approval)
                        .map(|d| d.observed_ms),
                ))
            } else if session.status == "question" {
                let matching = detail.filter(|d| d.kind == InboxPendingActionKind::Question);
                Some((
                    InboxPendingActionKind::Question,
                    matching.map(|d| d.summary.clone()).unwrap_or_default(),
                    matching.map(|d| d.observed_ms),
                ))
            } else if session.status == "blocked" {
                let matching = detail.filter(|d| d.kind == InboxPendingActionKind::Approval);
                Some((
                    InboxPendingActionKind::Approval,
                    matching.map(|d| d.summary.clone()).unwrap_or_default(),
                    matching.map(|d| d.observed_ms),
                ))
            } else {
                None
            };
            let Some((kind, summary, observed_ms)) = resolved else {
                continue;
            };
            let updated_ms = observed_ms
                .map(|ms| ms.max(session.updated_ms))
                .unwrap_or_else(|| {
                    if session.updated_ms > 0 {
                        session.updated_ms
                    } else {
                        live_now_ms()
                    }
                });
            // Keep empty titles empty so clients render localized "未命名会话" instead of raw hex IDs.
            let session_title = session.title.trim().to_owned();
            actions.push(InboxPendingAction {
                host_id: host_id.clone(),
                host_label: host_label.clone(),
                session_id: session.id.clone(),
                session_title,
                provider: session.provider.clone(),
                kind,
                summary,
                updated_ms,
            });
        }
        for (key, live_session) in remaining.into_values() {
            let (kind, summary) = if let Some(question) = live_session.question.as_ref() {
                (InboxPendingActionKind::Question, question_summary(question))
            } else if let Some(approval) = live_session.approval.as_ref() {
                (InboxPendingActionKind::Approval, approval_summary(approval))
            } else {
                continue;
            };
            let agent = live_session
                .agent
                .as_ref()
                .and_then(|bound| s.agents.iter().find(|a| a.terminal_id == bound.terminal));
            let provider = agent
                .and_then(|a| {
                    a.agent_session
                        .as_ref()
                        .map(|sess| sess.agent.clone())
                        .or_else(|| a.agent.clone())
                })
                .unwrap_or_default();
            let session_title = agent
                .and_then(|a| a.title.clone().or_else(|| a.name.clone()))
                .map(|t| t.trim().to_owned())
                .unwrap_or_default();
            let updated_ms = self
                .pending_details
                .get(&key.conversation)
                .filter(|d| d.kind == kind && d.observed_ms > 0)
                .map(|d| d.observed_ms)
                .unwrap_or_else(live_now_ms);
            actions.push(InboxPendingAction {
                host_id: host_id.clone(),
                host_label: host_label.clone(),
                session_id: key.conversation.clone(),
                session_title,
                provider,
                kind,
                summary,
                updated_ms,
            });
        }
        actions.sort_by(|a, b| {
            b.updated_ms
                .cmp(&a.updated_ms)
                .then_with(|| a.host_id.cmp(&b.host_id))
                .then_with(|| a.session_id.cmp(&b.session_id))
        });
        s.pending_action_count = actions.len().min(u32::MAX as usize) as u32;
        s.pending_actions = actions;
    }

    fn project(&mut self) {
        let Self {
            snapshot: s,
            selected,
            live,
            ..
        } = self;
        s.context = match selected {
            Some(key) => key.context(),
            None => ConversationKey::unselected_context(s.selected_host.as_deref()),
        };
        if let Some((key, session)) = selected
            .as_ref()
            .and_then(|key| live.get(key).map(|s| (key, s)))
        {
            s.selected_agent = session.agent.as_ref().map(|a| a.terminal.clone());
            s.agent_output.clone_from(&session.agent_output);
            s.conversation = session.conversation.clone();
            s.conversation_journal = session.journal.clone();
            s.conversation_revision = session.revision;
            s.conversation_available = session.available;
            s.history_status.clone_from(&session.history_status);
            // Opening a child for inspection does not transfer its parent's
            // responsibility. Retain runtime facts, but expose no user cards.
            if (session.approval.is_some() || session.question.is_some())
                && s.sessions
                    .iter()
                    .any(|row| row.id == key.conversation && row.delegated_child)
            {
                s.approval = None;
                s.question = None;
            } else {
                s.approval.clone_from(&session.approval);
                s.question.clone_from(&session.question);
            }
            s.response_activity = session.response_activity;
            s.active_tool.clone_from(&session.active_tool);
            s.turn_intent = session.turn_intent.clone().or_else(|| {
                if !history_turn_active(session.response_activity)
                    || session.conversation.is_empty()
                {
                    return None;
                }
                let start = session
                    .conversation
                    .iter()
                    .rposition(|item| {
                        item.role == Role::User && item.question_replies().next().is_none()
                    })
                    .map(|i| i + 1)
                    .unwrap_or(0);
                let tail: Vec<Item> = session.conversation[start..]
                    .iter()
                    .map(|item| item.as_ref().clone())
                    .collect();
                kite_agent::derive_turn_intent(&tail)
            });
            s.agent_pause = session.agent_pause;
            s.composer.clone_from(&session.composer);
            if session.agent.as_ref().is_some_and(|agent| !agent.confirmed) {
                s.composer.ready = false;
                s.composer.loading = true;
                s.agent_pause = AgentPause::Unknown;
            }
        } else {
            s.selected_agent = None;
            s.agent_output.clear();
            s.conversation = Arc::new(Vec::new());
            s.conversation_journal = Arc::new(VecDeque::new());
            s.conversation_revision = live.revision_floor;
            s.conversation_available = false;
            s.history_status = HistoryStatus::default();
            s.approval = None;
            s.question = None;
            s.response_activity = ResponseActivity::Idle;
            s.active_tool = None;
            s.turn_intent = None;
            s.agent_pause = AgentPause::Running;
            s.composer = Composer::default();
        }
        self.project_pending_actions();
    }
}

impl AppCore {
    pub(super) fn update_state<T>(&self, f: impl FnOnce(&mut CoreState) -> T) -> T {
        let mut state = lock(&self.state);
        let previous = state.selected.clone();
        let value = f(&mut state);
        let selection_changed = state.selected != previous;
        self.publish(state);
        if selection_changed {
            self.workspace_wake.notify_one();
        }
        value
    }
    /// Apply a change to one conversation; only the selected one is published.
    pub(super) fn update_live<T>(
        &self,
        key: &ConversationKey,
        f: impl FnOnce(&mut LiveSession) -> T,
    ) -> Option<T> {
        let mut state = lock(&self.state);
        let value = f(state.live.get_mut(key)?);
        if state.selected.as_ref() == Some(key) {
            self.publish(state);
        }
        Some(value)
    }
    /// Mutates a `LiveSession` and returns any reconciled `Snapshot` for the
    /// caller to deliver to `self.observer` *after* releasing outer locks (such
    /// as `chat_clients`).
    pub(super) fn update_live_deferred<T>(
        &self,
        key: &ConversationKey,
        f: impl FnOnce(&mut LiveSession) -> T,
    ) -> (Option<T>, Option<Snapshot>) {
        let mut state = lock(&self.state);
        let Some(live) = state.live.get_mut(key) else {
            return (None, None);
        };
        let value = f(live);
        let snapshot = if state.selected.as_ref() == Some(key) {
            self.reconcile(&mut state);
            self.apply_unread_projection(&mut state.snapshot);
            state.snapshot.revision = state.snapshot.revision.saturating_add(1);
            Some(state.snapshot.clone())
        } else {
            None
        };
        (Some(value), snapshot)
    }
    pub(super) fn read_live<T>(
        &self,
        key: &ConversationKey,
        f: impl FnOnce(&LiveSession) -> T,
    ) -> Option<T> {
        lock(&self.state).live.get(key).map(f)
    }
    pub(super) fn selected(&self) -> Option<ConversationKey> {
        lock(&self.state).selected.clone()
    }
    /// Retained runtime is readable while its source is missing, but is not an
    /// authority to submit input, even for a nonselected conversation.
    pub(super) fn require_confirmed_agent(
        &self,
        host: &str,
        agent: &Agent,
    ) -> Result<(), AppError> {
        let key = self.agent_conversation(host, agent);
        if self.read_live(&key, |live| {
            live.agent.as_ref().is_some_and(|bound| !bound.confirmed)
        }) == Some(true)
        {
            return Err(AppError::State("agent identity is not confirmed".into()));
        }
        Ok(())
    }
    pub(super) fn publish(&self, mut state: std::sync::MutexGuard<'_, CoreState>) {
        self.reconcile(&mut state);
        self.apply_unread_projection(&mut state.snapshot);
        state.snapshot.revision = state.snapshot.revision.saturating_add(1);
        let snapshot = state.snapshot.clone();
        drop(state);
        self.observer.changed(snapshot);
    }
    /// The catalog and live agents decide which pane serves each conversation; every
    /// publication re-derives that and projects the selected session from it. Returns
    /// whether that changed what the selected session shows.
    fn reconcile(&self, state: &mut CoreState) -> bool {
        let previous = state.selected.clone();
        let mut changed = false;
        if state.selected.as_ref().map(|key| &key.host) != state.snapshot.selected_host.as_ref()
            && state.selected.take().is_some()
        {
            changed = true;
        }
        let book = lock(&self.session_book);
        changed |= state.live.promote(
            &book,
            state.snapshot.selected_host.as_deref(),
            &state.snapshot.agents,
            &mut state.selected,
        );
        let paused = lock(&self.paused_processes);
        let agents = &state.snapshot.agents;
        for (key, live) in &mut state.live.sessions {
            // Once the pane reports a thread, the record alone decides.
            if live.launching.as_ref().is_some_and(|terminal| {
                agents
                    .iter()
                    .any(|a| &a.terminal_id == terminal && a.agent_session.is_some())
            }) {
                live.launching = None;
            }
            let agent = sessions::conversation_agent(key, &book, agents, live.launching.as_deref())
                .map(|agent| AgentBinding::new(&key.host, agent));
            // Only a previously verified binding gets a reporting-gap grace period.
            // A catalog's old terminal ID alone cannot bind an unrelated pane.
            let reporting_gap = sessions::saved_record(key, &book)
                .filter(|record| !record.archived && agent.is_none())
                .and_then(|record| record.reference.as_ref())
                .zip(live.agent.as_ref())
                .is_some_and(|(reference, bound)| {
                    bound.thread.as_ref() == Some(&ConversationKey::history_key(reference))
                        && agents.iter().any(|agent| {
                            agent.terminal_id == bound.terminal
                                && agent.agent.as_deref() == Some(reference.agent.as_str())
                                && agent.agent_session.is_none()
                        })
                });
            if reporting_gap {
                let bound = live.agent.as_mut().unwrap();
                changed |= bound.confirmed && state.selected.as_ref() == Some(key);
                bound.confirmed = false;
                continue;
            }
            let rebound = live.rebind(agent, |a| {
                paused.contains_key(&pane_key(&key.host, &a.terminal))
            });
            changed |= rebound && state.selected.as_ref() == Some(key);
        }
        drop(paused);
        let session = state
            .selected
            .as_ref()
            .and_then(|key| sessions::saved_record(key, &book))
            .map(|record| record.id.clone());
        drop(book);
        changed |= state.snapshot.selected_session != session;
        state.snapshot.selected_session = session;
        state.project();
        if state.selected != previous {
            state.selection_commit_seq = state.selection_commit_seq.wrapping_add(1);
            self.workspace_wake.notify_one();
        }
        changed
    }
    /// A conversation's saved cache, read outside the state lock because it can be
    /// a whole transcript on disk. Live sessions already hold theirs.
    pub(super) fn live_seed(&self, key: &ConversationKey) -> Option<CachedConversation> {
        if self.read_live(key, |_| ()).is_some() {
            return None;
        }
        self.cached_history(key)
    }
}

/// Atomic snapshot of selection state captured under a single `AppCore.state` lock.
/// Used by background/derived selection updates (`sync_sessions`, `preferred_conversation`,
/// `AdvanceBackgroundLocal`, `apply_session_archive_with_agents`, `apply_session_deletion`)
/// to detect BOTH generation bumps AND same-generation selection commits (OCC TOCTOU).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct SelectionPremise {
    pub(super) intent_gen: u64,
    pub(super) commit_seq: u64,
    pub(super) selected: Option<ConversationKey>,
}

/// Persisted `SessionBook.selected` update committed atomically while holding
/// `AppCore.state` (strict DAG lock order: `AppCore.state -> session_book`)
/// BEFORE `state` is released and `Observer::changed` is invoked.
pub(super) struct SelectedPersistence {
    pub(super) host: String,
    pub(super) session_id: Option<String>,
}

/// Outcome of an atomic selection commit under `AppCore.state`.
pub(super) struct SelectionCommit {
    pub(super) applied: bool,
    /// Non-`None` when `SessionBook` requires flushing to at least this sequence.
    pub(super) book_dirty_seq: Option<u64>,
    /// `CoreState::selection_commit_seq` observed right after committing (when `applied`).
    pub(super) commit_seq: Option<u64>,
}

impl AppCore {
    /// Atomically captures `(intent_gen, commit_seq, selected)` under a single `self.state` lock.
    pub(super) fn selection_premise(&self) -> SelectionPremise {
        let state = lock(&self.state);
        SelectionPremise {
            intent_gen: self.selection_generation.load(Ordering::SeqCst),
            commit_seq: state.selection_commit_seq,
            selected: state.selected.clone(),
        }
    }

    /// Atomically captures `SelectionPremise` and the current `Snapshot` under one `self.state` lock.
    pub(super) fn selection_premise_with_snapshot(&self) -> (SelectionPremise, Snapshot) {
        let state = lock(&self.state);
        let premise = SelectionPremise {
            intent_gen: self.selection_generation.load(Ordering::SeqCst),
            commit_seq: state.selection_commit_seq,
            selected: state.selected.clone(),
        };
        (premise, state.snapshot.clone())
    }

    /// Returns true iff both `selection_generation` and `selection_commit_seq` still match
    /// an earlier commit (used after releasing `state` and running observer callbacks).
    pub(super) fn selection_commit_matches(
        &self,
        expected_gen: u64,
        expected_commit_seq: u64,
    ) -> bool {
        let state = lock(&self.state);
        self.selection_generation.load(Ordering::SeqCst) == expected_gen
            && state.selection_commit_seq == expected_commit_seq
    }

    /// Applies a persisted `SessionBook.selected` update while `self.state` is locked.
    /// Strict lock order: `AppCore.state -> session_book` (never touches `store` or disk).
    fn apply_selected_persistence_locked(
        &self,
        persist: Option<SelectedPersistence>,
    ) -> Option<u64> {
        let persist = persist?;
        let mut book = lock(&self.session_book);
        if book.selected.get(&persist.host) != Some(&persist.session_id) {
            book.selected.insert(persist.host, persist.session_id);
            Some(self.persister.mark_session_book_dirty())
        } else {
            let current = self.persister.current_session_book_dirty_seq();
            (current > 0).then_some(current)
        }
    }

    fn apply_selection_transition_locked(
        state: &mut CoreState,
        next: Option<ConversationKey>,
        seed: Option<CachedConversation>,
    ) {
        if state.selected != next
            && let Some(old) = state.selected.as_ref()
            && let Some(live) = state.live.get_mut(old)
        {
            live.cancel_page();
            live.cancel_history_source();
        }
        if let Some(key) = &next {
            state.live.view(key, seed);
        }
        if state.selected != next
            && state
                .snapshot
                .failure
                .as_ref()
                .is_some_and(|failure| failure.code == FailureCode::AgentStart)
        {
            state.snapshot.failure = None;
        }
        state.selected = next;
        state.selection_commit_seq = state.selection_commit_seq.wrapping_add(1);
    }

    /// Point the selection at `next` and publish `f` with it. Everything session
    /// scoped comes along with that session's object.
    pub(super) fn select(&self, next: Option<ConversationKey>, f: impl FnOnce(&mut Snapshot)) {
        self.select_state(next, |state| f(&mut state.snapshot));
    }

    pub(super) fn select_state(
        &self,
        next: Option<ConversationKey>,
        f: impl FnOnce(&mut CoreState),
    ) {
        self.commit_selection_unconditional(next, None, f);
    }

    /// Atomically applies `next`, runs `f(state)`, persists `SessionBook.selected` under
    /// `self.state` (before dropping `state` and invoking the observer), reconciles, and publishes.
    pub(super) fn commit_selection_unconditional(
        &self,
        next: Option<ConversationKey>,
        persist: Option<SelectedPersistence>,
        f: impl FnOnce(&mut CoreState),
    ) -> SelectionCommit {
        let seed = next.as_ref().and_then(|key| self.live_seed(key));
        let (book_dirty_seq, commit_seq, evicted, selected_agent_key) =
            self.update_state(|state| {
                Self::apply_selection_transition_locked(state, next, seed);
                f(state);
                let book_dirty_seq = self.apply_selected_persistence_locked(persist);
                // Promote (including the destination's seed) before applying the bound.
                self.reconcile(state);
                let commit_seq = state.selection_commit_seq;
                let selected_agent_key = state
                    .selected
                    .as_ref()
                    .and_then(|key| state.live.get(key))
                    .and_then(|live| live.agent.as_ref())
                    .map(|agent| agent.key.clone());
                (
                    book_dirty_seq,
                    commit_seq,
                    state.live.evict(state.selected.as_ref()),
                    selected_agent_key,
                )
            });
        if let Some(key) = selected_agent_key {
            self.touch_chat_client(&key);
        }
        self.retire(evicted);
        SelectionCommit {
            applied: true,
            book_dirty_seq,
            commit_seq: Some(commit_seq),
        }
    }

    /// Atomically verifies `predicate(state)` and CAS-advances `selection_generation`
    /// from `expected_gen` to `next_gen` under `self.state` before mutating `state.selected`
    /// and (when applied) `SessionBook.selected`, all strictly BEFORE releasing `state`
    /// and invoking `Observer::changed`. Always runs `f(state, applied)`.
    pub(super) fn commit_selection_cas_generation(
        &self,
        expected_gen: u64,
        next_gen: u64,
        next: Option<ConversationKey>,
        persist: Option<SelectedPersistence>,
        predicate: impl FnOnce(&CoreState) -> bool,
        f: impl FnOnce(&mut CoreState, bool),
    ) -> SelectionCommit {
        let seed = next.as_ref().and_then(|key| self.live_seed(key));
        let (applied, book_dirty_seq, commit_seq, evicted, selected_agent_key) =
            self.update_state(|state| {
                let applied = predicate(state)
                    && self
                        .selection_generation
                        .compare_exchange(
                            expected_gen,
                            next_gen,
                            Ordering::SeqCst,
                            Ordering::SeqCst,
                        )
                        .is_ok();
                if applied {
                    Self::apply_selection_transition_locked(state, next, seed);
                }
                f(state, applied);
                let book_dirty_seq = if applied {
                    self.apply_selected_persistence_locked(persist)
                } else {
                    None
                };
                self.reconcile(state);
                let commit_seq = applied.then_some(state.selection_commit_seq);
                let selected_agent_key = if applied {
                    state
                        .selected
                        .as_ref()
                        .and_then(|key| state.live.get(key))
                        .and_then(|live| live.agent.as_ref())
                        .map(|agent| agent.key.clone())
                } else {
                    None
                };
                (
                    applied,
                    book_dirty_seq,
                    commit_seq,
                    state.live.evict(state.selected.as_ref()),
                    selected_agent_key,
                )
            });
        if let Some(key) = selected_agent_key {
            self.touch_chat_client(&key);
        }
        self.retire(evicted);
        SelectionCommit {
            applied,
            book_dirty_seq,
            commit_seq,
        }
    }

    /// Atomically selects `next` and commits `persist` into `SessionBook.selected` ONLY if
    /// `selection_generation` still matches `expected_gen` under `self.state` — strictly
    /// BEFORE releasing `state` and invoking `Observer::changed`. Used for explicit user-intent
    /// actions that bumped their own unique `expected_gen`. Always runs `f(state, applied)`.
    pub(super) fn commit_selection_if_generation(
        &self,
        expected_gen: u64,
        next: Option<ConversationKey>,
        persist: Option<SelectedPersistence>,
        f: impl FnOnce(&mut CoreState, bool),
    ) -> SelectionCommit {
        let seed = next.as_ref().and_then(|key| self.live_seed(key));
        let (applied, book_dirty_seq, commit_seq, evicted, selected_agent_key) =
            self.update_state(|state| {
                let applied = self.selection_generation.load(Ordering::SeqCst) == expected_gen;
                if applied {
                    Self::apply_selection_transition_locked(state, next, seed);
                }
                f(state, applied);
                let book_dirty_seq = if applied {
                    self.apply_selected_persistence_locked(persist)
                } else {
                    None
                };
                self.reconcile(state);
                let commit_seq = applied.then_some(state.selection_commit_seq);
                let selected_agent_key = if applied {
                    state
                        .selected
                        .as_ref()
                        .and_then(|key| state.live.get(key))
                        .and_then(|live| live.agent.as_ref())
                        .map(|agent| agent.key.clone())
                } else {
                    None
                };
                (
                    applied,
                    book_dirty_seq,
                    commit_seq,
                    state.live.evict(state.selected.as_ref()),
                    selected_agent_key,
                )
            });
        if let Some(key) = selected_agent_key {
            self.touch_chat_client(&key);
        }
        self.retire(evicted);
        SelectionCommit {
            applied,
            book_dirty_seq,
            commit_seq,
        }
    }

    /// Atomically selects `next` and commits `persist` into `SessionBook.selected` ONLY if
    /// the entire OCC `premise` (`intent_gen`, `selection_commit_seq`, AND `state.selected`)
    /// still matches under `self.state` — closing the same-generation TOCTOU window for all
    /// background/derived selection updates. Always runs `f(state, applied)` so non-selection
    /// state (rows, agents, live cleanup) still applies when the premise was invalidated.
    pub(super) fn commit_selection_if_premise(
        &self,
        premise: &SelectionPremise,
        next: Option<ConversationKey>,
        persist: Option<SelectedPersistence>,
        f: impl FnOnce(&mut CoreState, bool),
    ) -> SelectionCommit {
        let seed = next.as_ref().and_then(|key| self.live_seed(key));
        let (applied, book_dirty_seq, commit_seq, evicted, selected_agent_key) =
            self.update_state(|state| {
                let applied = self.selection_generation.load(Ordering::SeqCst)
                    == premise.intent_gen
                    && state.selection_commit_seq == premise.commit_seq
                    && state.selected == premise.selected;
                if applied {
                    Self::apply_selection_transition_locked(state, next, seed);
                }
                f(state, applied);
                let book_dirty_seq = if applied {
                    self.apply_selected_persistence_locked(persist)
                } else {
                    None
                };
                self.reconcile(state);
                let commit_seq = applied.then_some(state.selection_commit_seq);
                let selected_agent_key = if applied {
                    state
                        .selected
                        .as_ref()
                        .and_then(|key| state.live.get(key))
                        .and_then(|live| live.agent.as_ref())
                        .map(|agent| agent.key.clone())
                } else {
                    None
                };
                (
                    applied,
                    book_dirty_seq,
                    commit_seq,
                    state.live.evict(state.selected.as_ref()),
                    selected_agent_key,
                )
            });
        if let Some(key) = selected_agent_key {
            self.touch_chat_client(&key);
        }
        self.retire(evicted);
        SelectionCommit {
            applied,
            book_dirty_seq,
            commit_seq,
        }
    }

    pub(super) fn cancel_selected_history_source(&self) {
        let mut state = lock(&self.state);
        if let Some(key) = state.selected.clone()
            && let Some(live) = state.live.get_mut(&key)
        {
            live.cancel_history_source();
        }
    }
}

impl AppCore {
    /// Approvals and questions reach their own conversation while another is on
    /// screen. The selected one also has terminal state, read by `refresh_agent`.
    pub(super) fn route_runtime(&self, routed: Vec<(ConversationKey, RuntimeState)>) {
        let selected = self.selected();
        let routed: Vec<_> = routed
            .into_iter()
            .filter(|(key, _)| Some(key) != selected.as_ref())
            .filter(|(key, runtime)| {
                runtime.approval().is_some()
                    || runtime.question().is_some()
                    || self.read_live(key, |_| ()).is_some()
            })
            .map(|(key, runtime)| {
                let seed = self.live_seed(&key);
                (key, runtime, seed)
            })
            .collect();
        if routed.is_empty() {
            return;
        }
        let evicted = {
            let mut state = lock(&self.state);
            let before_pending = state.snapshot.pending_actions.clone();
            let mut runtimes = Vec::with_capacity(routed.len());
            for (key, runtime, seed) in routed {
                state.live.open(&key, seed);
                runtimes.push((key, runtime));
            }
            // Bind first: a new binding starts from an empty runtime.
            let changed = self.reconcile(&mut state);
            for (key, runtime) in runtimes {
                if let Some(live) = state
                    .live
                    .get_mut(&key)
                    .filter(|l| l.active_agent().is_some())
                {
                    live.route(&runtime);
                }
            }
            state.project_pending_actions();
            let pending_changed = state.snapshot.pending_actions != before_pending;
            let selected = state.selected.clone();
            let evicted = state.live.evict(selected.as_ref());
            if changed || pending_changed {
                self.publish(state);
            }
            evicted
        };
        self.retire(evicted);
    }
    /// Sessions leaving the bounded set keep their transcript in the saved cache.
    pub(super) fn retire(&self, sessions: Vec<(ConversationKey, LiveSession)>) {
        if sessions.is_empty() {
            return;
        }
        for (key, live) in &sessions {
            if !live.base_conversation.is_empty()
                && self.session_record(&key.host, &key.conversation).is_some()
                && let Err(error) =
                    self.cache_conversation(key, &live.base_conversation, live.available)
            {
                self.report(&error);
            }
        }
        if let Err(error) = self.flush_history_caches(true) {
            self.report(&error);
        }
    }

    pub(super) fn persist_live_histories(&self) -> Result<(), AppError> {
        let histories: Vec<_> = lock(&self.state)
            .live
            .sessions
            .iter()
            .map(|(key, live)| (key.clone(), live.base_conversation.clone(), live.available))
            .collect();
        for (key, messages, available) in histories {
            if !messages.is_empty() && self.session_record(&key.host, &key.conversation).is_some() {
                self.cache_conversation(&key, &messages, available)?;
            }
        }
        self.flush_history_caches(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kite_agent::sessions::{Catalog, Record};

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
    fn key(id: &str) -> ConversationKey {
        ConversationKey::new("host", id)
    }
    fn message(id: &str) -> ItemRef {
        Arc::new(Item::new(
            id.into(),
            Role::Assistant,
            vec![Block::Text(format!("body of {id}"))],
        ))
    }
    fn approval(id: &str) -> Approval {
        Approval {
            id: id.into(),
            prompt: "Proceed?".into(),
            explanation: None,
            command: None,
            working_directory: None,
            operation: None,
            details: Vec::new(),
            choices: Vec::new(),
        }
    }
    /// A core on one host whose catalog holds the given saved conversations.
    fn core(ids: &[&str]) -> (Arc<AppCore>, tempfile::TempDir) {
        core_with_observer(ids, Arc::new(Silent))
    }
    fn core_with_observer(
        ids: &[&str],
        observer: Arc<dyn Observer>,
    ) -> (Arc<AppCore>, tempfile::TempDir) {
        let directory = tempfile::tempdir().unwrap();
        let core = AppCore::new(Arc::new(Secrets), observer);
        *lock(&core.store) = Some(Store::open(directory.path()).unwrap());
        core.install_catalog(
            "host",
            &Catalog {
                revision: 1,
                now_ms: 1,
                sessions: ids
                    .iter()
                    .map(|id| Record::draft((*id).into(), "codex".into(), String::new(), None, 1))
                    .collect(),
            },
        )
        .unwrap();
        core.update(|s| s.selected_host = Some("host".into()));
        (core, directory)
    }
    fn show(core: &AppCore, id: &str) {
        core.select(Some(key(id)), |_| {});
    }

    #[tokio::test]
    async fn switching_conversations_cancels_the_waiting_history_source() {
        let (core, _directory) = core(&["a", "b"]);
        show(&core, "a");
        let (sender, aborted) = tokio::sync::oneshot::channel::<()>();
        let job = tokio::spawn(async move {
            let _sender = sender;
            std::future::pending().await
        });
        core.update_live(&key("a"), |live| live.source_job = Some(job));
        show(&core, "b");
        show(&core, "a");
        assert_eq!(
            core.read_live(&key("a"), |live| live.source_job.is_none()),
            Some(true)
        );
        tokio::time::timeout(Duration::from_secs(1), aborted)
            .await
            .expect("the old history source must stop")
            .expect_err("the old task must drop the sender when aborted");
    }

    #[tokio::test]
    async fn starting_a_turn_wakes_the_waiting_history_source_once() {
        let mut live = LiveSession::new(0, None);
        live.source_job = Some(tokio::spawn(std::future::pending()));
        let mut runtime = RuntimeState::default();
        let revision = runtime.history_revision();
        runtime.ingest(
            &serde_json::json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"new"}}}),
            "t",
        );
        assert_eq!(runtime.history_revision(), revision);
        live.route(&runtime);
        assert_eq!(live.response_activity, ResponseActivity::Thinking);
        tokio::time::timeout(Duration::ZERO, live.history_wake.notified())
            .await
            .expect("new turn must wake history before a provider record completes");
        live.route(&runtime);
        assert!(
            tokio::time::timeout(Duration::ZERO, live.history_wake.notified())
                .await
                .is_err()
        );
    }

    #[test]
    fn child_questions_and_approvals_stay_with_parent_even_when_inspecting_child() {
        let mut child = Record::draft("worker".into(), "codex".into(), "Worker".into(), None, 1);
        child.delegation = Some(
            serde_json::from_value(serde_json::json!({
                "parent": {"machine":"other", "sessionId":"parent"}, "policy":"human_in_the_loop"
            }))
            .unwrap(),
        );
        let mut state = CoreState::default();
        state.snapshot.selected_host = Some("host".into());
        state.snapshot.connection = ConnectionPhase::Connected;
        state.snapshot.sessions = sessions::views(&[child], &[], state.snapshot.session_sort);
        state.snapshot.sessions[0].status = "question".into();
        state.selected = Some(key("worker"));
        state.live.open(&key("worker"), None).question = Some(QuestionPrompt {
            id: "form".into(),
            questions: vec![],
            blocking: true,
        });
        state.project();
        assert!(state.snapshot.question.is_none());
        assert!(state.live.get(&key("worker")).unwrap().question.is_some());
        assert!(state.snapshot.pending_actions.is_empty());
        state.snapshot.sessions[0].status = "blocked".into();
        state.project();
        assert_eq!(state.snapshot.pending_action_count, 0);
        state.live.open(&key("worker"), None).approval = Some(approval("requires-parent"));
        state.pending_details.insert(
            "worker".into(),
            PendingActionDetail {
                kind: InboxPendingActionKind::Approval,
                summary: "check".into(),
                key: "fi:1".into(),
                observed_ms: 1,
            },
        );
        state.project();
        assert!(state.snapshot.approval.is_none());
        assert!(state.live.get(&key("worker")).unwrap().approval.is_some());
        assert_eq!(state.snapshot.pending_action_count, 0);
        // A standalone session can have a policy without having a parent.
        let row = &mut state.snapshot.sessions[0];
        row.delegation.as_mut().unwrap().parent = None;
        row.delegated_child = false;
        state.live.open(&key("worker"), None).approval = None;
        state.project();
        assert_eq!(
            state.snapshot.pending_actions[0].kind,
            InboxPendingActionKind::Question
        );
    }

    #[test]
    fn switching_away_and_back_keeps_the_same_runtime_without_clearing_it() {
        let (core, _directory) = core(&["a", "b"]);
        show(&core, "a");
        core.update_live(&key("a"), |live| {
            live.replace_conversation(vec![message("kept")], true);
            live.approval = Some(approval("kept"));
            live.response_activity = ResponseActivity::Tool;
            live.agent_output = "pane text".into();
        });
        let before = core.snapshot();
        assert_eq!(before.conversation_context(), "host/a");
        show(&core, "b");
        let other = core.snapshot();
        assert_eq!(other.conversation_context(), "host/b");
        assert!(other.conversation.is_empty() && other.approval.is_none());
        assert!(other.agent_output.is_empty());
        assert_eq!(other.response_activity, ResponseActivity::Idle);
        show(&core, "a");
        let after = core.snapshot();
        assert!(Arc::ptr_eq(&before.conversation, &after.conversation));
        assert_eq!(after.approval.unwrap().id, "kept");
        assert_eq!(after.agent_output, "pane text");
        assert_eq!(after.response_activity, ResponseActivity::Tool);
    }

    #[tokio::test]
    async fn repeated_transport_cleanup_keeps_saved_messages_but_retires_live_controls() {
        let observed = Arc::new(Recording::default());
        let (core, _directory) = core_with_observer(&["saved"], observed.clone());
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = pane("T", Some("thread")).agent_session;
        record.terminal_id = "T".into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        core.select(Some(key("saved")), |s| {
            s.agents = vec![pane("T", Some("thread"))]
        });
        core.open_session("saved".into()).await.unwrap();
        core.update(|s| {
            s.connection = ConnectionPhase::Reconnecting;
            s.agents = vec![pane("T", Some("thread"))];
        });
        let job = tokio::spawn(std::future::pending());
        let cancelled = job.abort_handle();
        core.update_live(&key("saved"), |live| {
            live.replace_conversation(vec![message("retained")], true);
            live.composer.ready = true;
            live.approval = Some(approval("expired"));
            live.response_activity = ResponseActivity::Tool;
            live.sync_job = Some(job);
        });
        core.update_state(|state| {
            state
                .live
                .open(&key("ephemeral"), None)
                .replace_conversation(vec![message("pane-only")], true);
        });
        let before = core.snapshot();
        lock(&observed.0).clear();
        for _ in 0..4 {
            core.disconnect_inner(false).await.unwrap();
            let after = core.snapshot();
            assert_eq!(after.conversation_context(), before.conversation_context());
            assert!(Arc::ptr_eq(&after.conversation, &before.conversation));
            assert_eq!(after.conversation_revision, before.conversation_revision);
            assert!(after.conversation_available);
            assert!(after.selected_agent.is_none());
            assert!(!after.composer.ready && after.approval.is_none() && after.question.is_none());
            assert_eq!(after.response_activity, ResponseActivity::Idle);
            let delta = core
                .conversation_since(&before.conversation_context(), before.conversation_revision);
            assert!(!delta.reset && delta.edits.is_empty());
            assert!(core.read_live(&key("ephemeral"), |_| ()).is_none());
        }
        tokio::task::yield_now().await;
        assert!(cancelled.is_finished());
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("T"));
        assert!(Arc::ptr_eq(
            &core.snapshot().conversation,
            &before.conversation
        ));
        assert!(!core.snapshot().composer.ready);
        for publication in lock(&observed.0).iter() {
            assert_eq!(
                publication.conversation_context(),
                before.conversation_context()
            );
            assert!(
                Arc::ptr_eq(&publication.conversation, &before.conversation),
                "A reconnect publication briefly emptied or replaced cached messages"
            );
            assert_eq!(
                publication.conversation_revision,
                before.conversation_revision
            );
        }
    }

    #[test]
    fn unselected_changes_are_not_published_and_never_reach_the_snapshot() {
        let (core, _directory) = core(&["a", "b"]);
        show(&core, "a");
        show(&core, "b");
        let published = core.snapshot().revision;
        core.update_live(&key("a"), |live| {
            live.replace_conversation(vec![message("late")], true);
            live.question = None;
        });
        let snapshot = core.snapshot();
        assert_eq!(snapshot.revision, published);
        assert!(snapshot.conversation.is_empty());
    }

    #[test]
    fn eviction_is_bounded_persists_first_and_keeps_selected_and_waiting_sessions() {
        let ids = ["a", "b", "c", "d", "e", "f", "g"];
        let (core, _directory) = core(&ids);
        show(&core, "a");
        core.update_live(&key("a"), |live| {
            live.replace_conversation(vec![message("waiting-history")], true);
            live.approval = Some(approval("waiting"));
        });
        for id in &ids[1..] {
            show(&core, id);
            core.update_live(&key(id), |live| {
                live.replace_conversation(vec![message(id)], true);
            });
        }
        let live: Vec<_> = {
            let state = lock(&core.state);
            state.live.sessions.keys().cloned().collect()
        };
        assert_eq!(live.len(), LIVE_LIMIT);
        assert!(live.contains(&key("a")), "pending approval evicted");
        assert!(live.contains(&key("g")), "selected session evicted");
        // Oldest unprotected first, and its transcript is already saved.
        assert!(!live.contains(&key("b")));
        lock(&core.session_book).histories.clear();
        let saved = core.cached_history(&key("b")).unwrap();
        assert_eq!(saved.messages[0].id, "b");
        // Reopening restores the transcript above any revision native could hold.
        let before = core.snapshot().conversation_revision;
        show(&core, "b");
        let reopened = core.snapshot();
        assert_eq!(reopened.conversation[0].id, "b");
        assert!(reopened.conversation_revision >= 1);
        assert!(core.conversation_since("host/b", before).reset);
    }

    #[test]
    fn a_full_set_of_waiting_sessions_is_retained_over_the_bound() {
        let ids = ["a", "b", "c", "d", "e", "f"];
        let (core, _directory) = core(&ids);
        for id in ids {
            show(&core, id);
            core.update_live(&key(id), |live| live.approval = Some(approval(id)));
        }
        assert_eq!(lock(&core.state).live.sessions.len(), ids.len());
    }

    #[test]
    fn a_new_agent_starts_from_an_empty_runtime_on_the_same_conversation() {
        let (core, _directory) = core(&["a"]);
        let mut record = Record::draft("a".into(), "codex".into(), String::new(), None, 1);
        record.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "thread".into(),
        });
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        let agent = |terminal: &str| -> Agent {
            serde_json::from_value(serde_json::json!({
                "terminal_id":terminal, "agent":"codex", "agent_status":"idle", "workspace_id":"w", "tab_id":"t", "pane_id":"p", "revision":1,
                "agent_session":{"source":"kite:codex","agent":"codex","kind":"id","value":"thread"}
            }))
            .unwrap()
        };
        core.select(Some(key("a")), |s| s.agents = vec![agent("one")]);
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("one"));
        core.update_live(&key("a"), |live| {
            live.replace_conversation(vec![message("kept")], true);
            live.approval = Some(approval("old"));
            live.composer.ready = true;
        });
        core.update(|s| s.agents = vec![agent("two")]);
        let moved = core.snapshot();
        assert_eq!(moved.selected_agent.as_deref(), Some("two"));
        assert!(moved.approval.is_none() && !moved.composer.ready);
        assert_eq!(moved.agent_pause, AgentPause::Running);
        assert_eq!(moved.conversation[0].id, "kept");
        lock(&core.paused_processes).insert(
            pane_key("host", "three"),
            process::Token {
                group: 1,
                started: 1,
                shell: None,
                detached_backend: None,
            },
        );
        core.update(|s| s.agents = vec![agent("three")]);
        assert_eq!(core.snapshot().agent_pause, AgentPause::Unknown);
    }

    fn pane(terminal: &str, thread: Option<&str>) -> Agent {
        let mut value = serde_json::json!({
            "terminal_id":terminal, "agent":"claude", "agent_status":"working", "workspace_id":"w", "tab_id":"t", "pane_id":"p", "revision":1
        });
        if let Some(thread) = thread {
            value["agent_session"] = serde_json::json!({
                "source":"kite:claude", "agent":"claude", "kind":"id", "value":thread
            });
        }
        serde_json::from_value(value).unwrap()
    }
    fn busy(core: &AppCore, id: &str) {
        core.update_live(&key(id), |live| {
            live.response_activity = ResponseActivity::Sending;
            live.agent_output = "pane text".into();
            live.approval = Some(approval("waiting"));
        });
    }
    fn assert_kept(core: &AppCore, terminal: &str) {
        let s = core.snapshot();
        assert_eq!(s.selected_agent.as_deref(), Some(terminal));
        assert_eq!(s.response_activity, ResponseActivity::Sending);
        assert_eq!(s.agent_output, "pane text");
        assert_eq!(s.approval.unwrap().id, "waiting");
    }
    fn assert_reset(core: &AppCore) {
        let s = core.snapshot();
        assert_eq!(s.response_activity, ResponseActivity::Idle);
        assert!(s.agent_output.is_empty() && s.approval.is_none());
    }
    /// A draft record bound to its pane by terminal, as `session-open` leaves it.
    fn draft_on_pane(id: &str, terminal: &str) -> (Arc<AppCore>, tempfile::TempDir) {
        let (core, directory) = core(&[]);
        let mut record = Record::draft(id.into(), "claude".into(), String::new(), None, 1);
        record.terminal_id = terminal.into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        (core, directory)
    }

    #[test]
    fn a_pane_learning_its_thread_keeps_the_running_conversation() {
        let (core, _directory) = draft_on_pane("draft", "T");
        core.select(Some(key("draft")), |s| s.agents = vec![pane("T", None)]);
        busy(&core, "draft");
        assert_kept(&core, "T");
        // The lookup key moves to the thread while everything on screen stays.
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        assert_kept(&core, "T");
        let expected = AgentKey::new("host", &pane("T", Some("thread")));
        assert_eq!(
            core.read_live(&key("draft"), |live| live
                .agent
                .as_ref()
                .unwrap()
                .key
                .clone()),
            Some(expected)
        );
    }

    #[test]
    fn another_thread_on_the_same_pane_is_another_agent_even_after_a_gap() {
        let (core, _directory) = draft_on_pane("draft", "T");
        core.select(Some(key("draft")), |s| {
            s.agents = vec![pane("T", Some("first"))]
        });
        busy(&core, "draft");
        // A brief loss of the thread is not a new agent.
        core.update(|s| s.agents = vec![pane("T", None)]);
        assert_kept(&core, "T");
        core.update(|s| s.agents = vec![pane("T", Some("first"))]);
        assert_kept(&core, "T");
        core.update(|s| s.agents = vec![pane("T", None)]);
        core.update(|s| s.agents = vec![pane("T", Some("second"))]);
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("T"));
        assert_reset(&core);
        busy(&core, "draft");
        core.update(|s| s.agents = vec![pane("T", Some("third"))]);
        assert_reset(&core);
    }

    /// A saved conversation whose thread is known, resumed on a pane still launching.
    fn saved_on_launching_pane(thread: &str) -> (Arc<AppCore>, tempfile::TempDir) {
        let (core, directory) = core(&[]);
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = pane("old", Some(thread)).agent_session;
        record.terminal_id = "T".into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        core.select_state(Some(key("saved")), |state| {
            state.snapshot.agents = vec![pane("T", None)];
            state.live.get_mut(&key("saved")).unwrap().launching = Some("T".into());
        });
        (core, directory)
    }

    #[test]
    fn a_resumed_pane_serves_its_conversation_before_it_reports_the_thread() {
        let (core, _directory) = saved_on_launching_pane("thread");
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("T"));
        busy(&core, "saved");
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        assert_kept(&core, "T");
        assert_eq!(
            core.read_live(&key("saved"), |live| live.launching.clone()),
            Some(None)
        );
    }

    #[test]
    fn a_resumed_pane_reporting_another_thread_stops_serving_the_conversation() {
        let (core, _directory) = saved_on_launching_pane("thread");
        busy(&core, "saved");
        core.update(|s| s.agents = vec![pane("T", Some("another"))]);
        assert!(core.snapshot().selected_agent.is_none());
        assert_reset(&core);
    }

    #[test]
    fn an_unrelated_session_less_pane_never_binds_to_a_saved_conversation() {
        let (core, _directory) = saved_on_launching_pane("thread");
        core.update_live(&key("saved"), |live| live.launching = None);
        core.update(|s| s.agents = vec![pane("T", None)]);
        assert!(core.snapshot().selected_agent.is_none());
    }

    #[test]
    fn routed_failure_belongs_to_one_turn_and_cannot_hide_a_disconnect() {
        let mut live = LiveSession::new(0, None);
        let mut runtime = RuntimeState::default();
        runtime.restore_failed_turn(
            runtime.turn_revision(),
            &serde_json::json!({"id":"saved","status":"failed","error":{"message":"busy"}}),
        );
        live.route(&runtime);
        assert_eq!(live.response_activity, ResponseActivity::Failed);
        assert_eq!(live.composer.details, "busy");
        assert_eq!(
            live.composer.failure_item_id.as_deref(),
            Some("turn-error-saved")
        );
        runtime.disconnected();
        live.route(&runtime);
        assert!(live.composer.failure_item_id.is_none());
        assert_eq!(live.composer.details, "chat connection closed");
    }

    #[test]
    fn routing_a_session_does_not_count_as_viewing_it() {
        let (core, _directory) = core(&["a", "b", "c", "d", "e"]);
        for id in ["a", "b", "c", "d"] {
            show(&core, id);
        }
        core.route_runtime(vec![(key("a"), RuntimeState::default())]);
        show(&core, "e");
        let state = lock(&core.state);
        assert!(!state.live.sessions.contains_key(&key("a")));
        assert!(state.live.sessions.contains_key(&key("b")));
    }

    #[derive(Default)]
    struct Recording(Mutex<Vec<Snapshot>>);
    impl Observer for Recording {
        fn changed(&self, snapshot: Snapshot) {
            lock(&self.0).push(snapshot);
        }
    }

    #[test]
    fn routing_publishes_only_when_it_changed_what_the_selected_session_shows() {
        let observed = Arc::new(Recording::default());
        let core = AppCore::new(Arc::new(Secrets), observed.clone());
        let mut record = Record::draft("a".into(), "claude".into(), String::new(), None, 1);
        record.reference = pane("T", Some("thread")).agent_session;
        let catalog = |revision, sessions| Catalog {
            revision,
            now_ms: 1,
            sessions,
        };
        let other = Record::draft("b".into(), "claude".into(), String::new(), None, 1);
        core.install_catalog("host", &catalog(1, vec![record.clone(), other.clone()]))
            .unwrap();
        core.select(Some(key("b")), |s| {
            s.selected_host = Some("host".into());
            s.agents = vec![pane("T", Some("thread"))];
        });
        core.select(Some(key("a")), |_| {});
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("T"));
        let published = lock(&observed.0).len();
        core.route_runtime(vec![(key("b"), RuntimeState::default())]);
        assert_eq!(lock(&observed.0).len(), published);
        // The catalog changed underneath: this reconcile is the first to see it.
        record.archived = true;
        core.install_catalog("host", &catalog(2, vec![record, other]))
            .unwrap();
        core.route_runtime(vec![(key("b"), RuntimeState::default())]);
        assert_eq!(lock(&observed.0).len(), published + 1);
        assert!(lock(&observed.0).last().unwrap().selected_agent.is_none());
    }

    #[test]
    fn recorded_conversation_keeps_runtime_and_blocks_input_during_a_thread_reporting_gap() {
        let (core, _directory) = saved_on_launching_pane("thread");
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        busy(&core, "saved");
        core.update_live(&key("saved"), |live| live.composer.ready = true);
        core.update(|s| s.agents = vec![pane("T", None)]);
        assert_eq!(core.snapshot().response_activity, ResponseActivity::Sending);
        assert_eq!(
            core.snapshot().approval.as_ref().map(|a| a.id.as_str()),
            Some("waiting")
        );
        let snapshot = core.snapshot();
        assert!(!snapshot.composer.ready);
        assert_eq!(snapshot.agent_pause, AgentPause::Unknown);
        assert!(
            core.require_confirmed_agent("host", &pane("T", None))
                .is_err()
        );
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        assert_kept(&core, "T");
        assert!(core.snapshot().composer.ready);
        assert_eq!(core.snapshot().agent_pause, AgentPause::Running);
        assert!(
            core.require_confirmed_agent("host", &pane("T", Some("thread")))
                .is_ok()
        );
    }

    #[test]
    fn catalog_registration_keeps_the_pending_prompt_on_the_selected_conversation() {
        let (core, _directory) = core(&[]);
        let agent = pane("T", Some("thread"));
        core.select(Some(key("T")), |s| s.agents = vec![agent.clone()]);
        core.update_live(&key("T"), |live| {
            live.stage_pending(PendingItem::new(
                Item::new(
                    "local-prompt".into(),
                    Role::User,
                    vec![Block::Text("accepted prompt".into())],
                ),
                BTreeSet::new(),
            ));
        });
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = agent.agent_session.clone();
        record.terminal_id = "T".into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        // sync_sessions selects the matching catalog identity when it first appears.
        core.select(Some(key("saved")), |_| {});
        assert_eq!(core.snapshot().selected_session.as_deref(), Some("saved"));
        assert_eq!(
            core.snapshot()
                .conversation
                .iter()
                .map(|m| m.id.as_str())
                .collect::<Vec<_>>(),
            ["local-prompt"]
        );
        assert_eq!(
            core.read_live(&key("saved"), |live| live.pending.len()),
            Some(1)
        );
    }

    #[test]
    fn registration_does_not_leave_a_protected_unreachable_runtime() {
        let (core, _directory) = core(&["a", "b", "c", "d", "e"]);
        let agent = pane("T", Some("thread"));
        core.select(Some(key("T")), |s| s.agents = vec![agent.clone()]);
        busy(&core, "T");
        let mut records: Vec<_> = ["a", "b", "c", "d", "e"]
            .into_iter()
            .map(|id| core.session_record("host", id).unwrap())
            .collect();
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = agent.agent_session.clone();
        record.terminal_id = "T".into();
        records.push(record);
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: records,
            },
        )
        .unwrap();
        core.select(Some(key("saved")), |_| {});
        // Polling and notification routes now address saved, not the old terminal key.
        show(&core, "a");
        core.route_runtime(vec![(key("saved"), RuntimeState::default())]);
        for id in ["b", "c", "d", "e"] {
            show(&core, id);
        }
        assert!(
            core.read_live(&key("T"), |_| ()).is_none(),
            "obsolete pane identity remains protected by stale approval"
        );
    }

    #[tokio::test]
    async fn registration_merges_the_saved_disk_cache_and_cancels_the_old_backfill() {
        let (core, _directory) = core(&["saved"]);
        core.cache_conversation(&key("saved"), &Arc::new(vec![message("cached")]), true)
            .unwrap();
        lock(&core.session_book).histories.clear();
        let agent = pane("T", Some("thread"));
        core.select(Some(key("T")), |s| s.agents = vec![agent.clone()]);
        let job = tokio::spawn(std::future::pending::<()>());
        let cancelled = job.abort_handle();
        core.update_live(&key("T"), |live| {
            live.sync_job = Some(job);
            live.composer.ready = true;
            live.approval = Some(approval("waiting"));
            live.stage_pending(PendingItem::new(
                Item::new(
                    "local-prompt".into(),
                    Role::User,
                    vec![Block::Text("accepted".into())],
                ),
                BTreeSet::new(),
            ));
        });
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = agent.agent_session.clone();
        record.terminal_id = "T".into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        // Even a telemetry publication adopts the full runtime without a selection command.
        core.update(|_| {});
        tokio::task::yield_now().await;
        assert!(cancelled.is_finished());
        let snapshot = core.snapshot();
        assert_eq!(snapshot.conversation_context(), "host/saved");
        assert_eq!(
            snapshot
                .conversation
                .iter()
                .map(|m| m.id.as_str())
                .collect::<Vec<_>>(),
            ["cached", "local-prompt"]
        );
        assert!(snapshot.composer.ready);
        assert_eq!(snapshot.approval.unwrap().id, "waiting");
        assert!(core.read_live(&key("T"), |_| ()).is_none());
        let echo = Arc::new(Item::new(
            "provider-echo".into(),
            Role::User,
            vec![Block::Text("accepted".into())],
        ));
        for _ in 0..2 {
            core.update_live(&key("saved"), |live| {
                live.publish_conversation(vec![message("cached"), echo.clone()], true)
            });
            assert_eq!(
                core.snapshot()
                    .conversation
                    .iter()
                    .map(|m| m.id.as_str())
                    .collect::<Vec<_>>(),
                ["cached", "provider-echo"]
            );
        }
    }

    #[test]
    fn registration_merges_an_already_open_destination_and_resets_its_delta() {
        let (core, _directory) = core(&[]);
        let agent = pane("T", Some("thread"));
        core.select(Some(key("saved")), |s| s.agents = vec![agent.clone()]);
        core.update_live(&key("saved"), |live| {
            live.stage_pending(PendingItem::new(
                Item::new(
                    "local-saved".into(),
                    Role::User,
                    vec![Block::Text("saved pending".into())],
                ),
                BTreeSet::new(),
            ))
        });
        let previous = core.snapshot().conversation_revision;
        core.select(Some(key("T")), |_| {});
        core.update_live(&key("T"), |live| {
            live.stage_pending(PendingItem::new(
                Item::new(
                    "local-pane".into(),
                    Role::User,
                    vec![Block::Text("pane pending".into())],
                ),
                BTreeSet::new(),
            ))
        });
        let mut record = Record::draft("saved".into(), "claude".into(), String::new(), None, 1);
        record.reference = agent.agent_session.clone();
        record.terminal_id = "T".into();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: vec![record],
            },
        )
        .unwrap();
        show(&core, "saved");
        assert_eq!(
            core.read_live(&key("saved"), |live| live.pending.len()),
            Some(2)
        );
        let ids: BTreeSet<_> = core
            .snapshot()
            .conversation
            .iter()
            .map(|m| m.id.clone())
            .collect();
        assert_eq!(
            ids,
            ["local-saved".to_owned(), "local-pane".to_owned()].into()
        );
        assert!(core.conversation_since("host/saved", previous).reset);
        assert!(core.read_live(&key("T"), |_| ()).is_none());
    }

    #[test]
    fn reporting_gap_ends_when_the_source_changes_disappears_or_is_archived() {
        for change in ["thread", "provider", "missing", "archived"] {
            let (core, _directory) = saved_on_launching_pane("thread");
            core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
            busy(&core, "saved");
            core.update(|s| s.agents = vec![pane("T", None)]);
            assert!(core.snapshot().approval.is_some());
            match change {
                "thread" => core.update(|s| s.agents = vec![pane("T", Some("another"))]),
                "provider" => core.update(|s| s.agents[0].agent = Some("codex".into())),
                "missing" => core.update(|s| s.agents.clear()),
                "archived" => {
                    let mut record = core.session_record("host", "saved").unwrap();
                    record.archived = true;
                    core.install_catalog(
                        "host",
                        &Catalog {
                            revision: 3,
                            now_ms: 1,
                            sessions: vec![record],
                        },
                    )
                    .unwrap();
                    core.update(|_| {});
                }
                _ => unreachable!(),
            }
            assert_reset(&core);
            assert!(core.snapshot().selected_agent.is_none(), "{change}");
        }
    }

    #[test]
    fn another_confirmed_pane_takes_over_during_a_reporting_gap() {
        let (core, _directory) = saved_on_launching_pane("thread");
        core.update(|s| s.agents = vec![pane("T", Some("thread"))]);
        busy(&core, "saved");
        core.update(|s| s.agents = vec![pane("T", None), pane("U", Some("thread"))]);
        assert_eq!(core.snapshot().selected_agent.as_deref(), Some("U"));
        assert_reset(&core);
    }

    #[test]
    fn registration_preserves_all_destination_caches_when_waiting_sessions_exceed_the_bound() {
        let (core, _directory) = core(&["saved-0", "saved-1", "saved-2", "saved-3", "saved-4"]);
        let agents: Vec<_> = (0..5)
            .map(|i| pane(&format!("T{i}"), Some(&format!("thread-{i}"))))
            .collect();
        let mut records = Vec::new();
        for (i, agent) in agents.iter().enumerate() {
            let id = format!("saved-{i}");
            core.cache_conversation(
                &key(&id),
                &Arc::new(vec![message(&format!("cached-{i}"))]),
                true,
            )
            .unwrap();
            core.select(Some(key(&agent.terminal_id)), |s| s.agents = agents.clone());
            busy(&core, &agent.terminal_id);
            let mut record = Record::draft(id, "claude".into(), String::new(), None, 1);
            record.reference = agent.agent_session.clone();
            record.terminal_id = agent.terminal_id.clone();
            records.push(record);
        }
        lock(&core.session_book).histories.clear();
        core.install_catalog(
            "host",
            &Catalog {
                revision: 2,
                now_ms: 1,
                sessions: records,
            },
        )
        .unwrap();
        core.update(|_| {});
        for (i, agent) in agents.iter().enumerate() {
            assert_eq!(
                core.read_live(&key(&format!("saved-{i}")), |live| live.conversation[0]
                    .id
                    .clone()),
                Some(format!("cached-{i}"))
            );
            assert!(core.read_live(&key(&agent.terminal_id), |_| ()).is_none());
        }
    }
}
