use super::*;
use kite_terminal::api::AgentSession;
use std::collections::HashMap;

pub type ItemRef = Arc<Item>;
pub type SharedItems = Arc<Vec<ItemRef>>;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HistoryStatus {
    pub loading: bool,
    pub complete: bool,
    pub has_older: bool,
    pub failed: bool,
    pub waiting: bool,
    pub details: String,
    pub has_interior_gap: bool,
    pub interior_gap_failed: bool,
    pub interior_gap_index: Option<usize>,
}

#[derive(Clone, Debug)]
pub struct ConversationEdit {
    pub revision: u64,
    pub at: usize,
    pub remove: usize,
    pub items: Vec<ItemRef>,
}
#[derive(Clone, Debug)]
pub struct ConversationDelta {
    pub context: String,
    pub revision: u64,
    pub reset: bool,
    pub edits: Vec<ConversationEdit>,
}

impl Snapshot {
    pub fn conversation_context(&self) -> String {
        self.context.clone()
    }
}

impl LiveSession {
    #[cfg(test)]
    pub(super) fn replace_conversation(&mut self, mut messages: Vec<ItemRef>, available: bool) {
        kite_agent::resolve_skill_labels(&mut messages, Arc::make_mut);
        self.base_conversation = Arc::new(messages.clone());
        self.commit_conversation(messages, available, false);
    }

    pub(super) fn commit_conversation(
        &mut self,
        mut messages: Vec<ItemRef>,
        available: bool,
        resolve_skills: bool,
    ) {
        if resolve_skills {
            kite_agent::resolve_skill_labels(&mut messages, Arc::make_mut);
        }
        let old = self.conversation.as_ref();
        let equal = |a: &ItemRef, b: &ItemRef| Arc::ptr_eq(a, b) || a == b;
        let mut head = 0;
        while head < old.len().min(messages.len()) && equal(&old[head], &messages[head]) {
            head += 1;
        }
        if head != old.len() || head != messages.len() {
            let mut tail = 0;
            while tail < (old.len() - head).min(messages.len() - head)
                && equal(
                    &old[old.len() - 1 - tail],
                    &messages[messages.len() - 1 - tail],
                )
            {
                tail += 1;
            }
            self.revision = self.revision.wrapping_add(1);
            let edit = ConversationEdit {
                revision: self.revision,
                at: head,
                remove: old.len() - head - tail,
                items: messages[head..messages.len() - tail].to_vec(),
            };
            let journal = Arc::make_mut(&mut self.journal);
            journal.push_back(edit);
            while journal.len() > 1
                && (journal.len() > 128
                    || journal
                        .iter()
                        .map(|e| e.items.iter().map(|m| m.payload_len()).sum::<usize>())
                        .sum::<usize>()
                        > 8 * 1024 * 1024)
            {
                journal.pop_front();
            }
            self.conversation = Arc::new(messages);
        }
        self.available = available;
    }
    fn sync_ready(&self, scope: &str) -> bool {
        self.sync_job.as_ref().is_none_or(JoinHandle::is_finished)
            && self.transcript.scope == scope
            && self.transcript.next().is_some()
            && (!self.transcript.failed || self.transcript.retry.ready(Instant::now()))
    }
    /// Apply one requested page. `None` once this task no longer owns the transcript.
    pub(super) fn ingest_page(
        &mut self,
        scope: &str,
        token: u64,
        request: &Request,
        page: &history::History,
    ) -> Option<bool> {
        if self.transcript.scope != scope || self.transcript.generation != token {
            return None;
        }
        let pending: Vec<Item> = self
            .conversation
            .iter()
            .filter(|m| m.id.starts_with("local-"))
            .map(|m| m.as_ref().clone())
            .collect();
        let transcript = &mut self.transcript;
        let before = transcript
            .ranges
            .iter()
            .map(|r| (r.start, r.end))
            .collect::<Vec<_>>();
        if page.available {
            transcript.ingest(page, Some(request));
        }
        let progressed = before
            != transcript
                .ranges
                .iter()
                .map(|r| (r.start, r.end))
                .collect::<Vec<_>>();
        transcript.failed = !page.available || !progressed;
        if transcript.failed {
            transcript.problem = if page.problem.is_empty() {
                "history page made no progress".into()
            } else {
                page.problem.clone()
            };
            transcript.retry.failed(Instant::now());
        } else {
            transcript.retry.reset();
        }
        let failed = transcript.failed;
        transcript.syncing = false;
        let messages = (!failed).then(|| transcript.presentation(Some(&pending)));
        self.history_status = self.transcript.status();
        if let Some(messages) = messages {
            self.publish_conversation(messages, true);
        }
        Some(!failed)
    }
}

#[derive(Clone)]
struct Range {
    start: u64,
    end: u64,
    start_cursor: String,
    end_cursor: String,
}
#[derive(Clone)]
pub(super) enum Request {
    Before(String),
    After(String),
}
impl Request {
    fn cursor(&self) -> &str {
        match self {
            Self::Before(s) | Self::After(s) => s,
        }
    }
    fn newer(&self) -> bool {
        matches!(self, Self::After(_))
    }
}
fn position(cursor: &str) -> Option<u64> {
    cursor.split(':').nth(2)?.parse().ok()
}
fn identity(cursor: &str) -> String {
    cursor.split(':').take(2).collect::<Vec<_>>().join(":")
}
fn observed_size(cursor: &str) -> u64 {
    cursor
        .split(':')
        .nth(3)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0)
}

#[derive(Default)]
pub(super) struct Transcript {
    scope: String,
    file: String,
    size: u64,
    records: HashMap<String, ((u64, u32), ItemRef)>,
    ranges: Vec<Range>,
    visible: Vec<ItemRef>,
    replacement_pending: bool,
    failed: bool,
    syncing: bool,
    pub(super) generation: u64,
    retry: ReadRetry,
    problem: String,
}

#[derive(Default)]
struct ReadRetry {
    attempts: u32,
    after: Option<Instant>,
}
impl ReadRetry {
    fn ready(&self, now: Instant) -> bool {
        self.after.is_none_or(|after| now >= after)
    }
    fn failed(&mut self, now: Instant) {
        self.attempts = (self.attempts + 1).min(5);
        self.after = Some(now + Duration::from_secs((1u64 << self.attempts).min(30)));
    }
    fn reset(&mut self) {
        *self = Self::default();
    }
}

impl Transcript {
    /// An authoritative history window already reconciles overlapping reads.
    /// Retained receipts outside that window must wait for ordered backfill.
    pub(super) fn windowed(&self) -> bool {
        self.replacement_pending || !self.ranges.is_empty()
    }
    pub(super) fn has_interior_gap(&self) -> bool {
        self.ranges
            .windows(2)
            .any(|pair| pair[0].end < pair[1].start)
    }
    pub(super) fn failed(&self) -> bool {
        self.failed
    }
    pub(super) fn earliest_start(&self) -> Option<u64> {
        self.ranges.first().map(|r| r.start)
    }
    pub(super) fn record_offset(&self, id: &str) -> Option<u64> {
        self.records.get(id).map(|((offset, _), _)| *offset)
    }
    fn interior_gap_index(&self) -> Option<usize> {
        let gap_end = self
            .ranges
            .windows(2)
            .find(|pair| pair[0].end < pair[1].start)?[1]
            .start;
        let idx = self
            .visible
            .iter()
            .position(|item| {
                self.records
                    .get(&item.id)
                    .is_some_and(|((offset, _), _)| *offset >= gap_end)
            })
            .unwrap_or(self.visible.len());
        Some(idx)
    }

    pub(super) fn cancel_sync(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.syncing = false;
    }
    pub(super) fn reset_retry(&mut self) {
        self.failed = false;
        self.problem.clear();
        self.retry.reset();
    }
    fn select(&mut self, scope: &str, cached: &[ItemRef]) {
        if self.scope != scope {
            *self = Self {
                scope: scope.into(),
                visible: cached.to_vec(),
                generation: self.generation.wrapping_add(1),
                ..Self::default()
            };
        }
    }
    pub(super) fn next(&self) -> Option<Request> {
        for pair in self.ranges.windows(2) {
            if pair[0].end < pair[1].start {
                return Some(Request::After(pair[0].end_cursor.clone()));
            }
        }
        self.ranges
            .first()
            .filter(|r| r.start > 0)
            .map(|r| Request::Before(r.start_cursor.clone()))
    }
    pub(super) fn status(&self) -> HistoryStatus {
        let has_interior_gap = self.has_interior_gap();
        HistoryStatus {
            loading: self.syncing,
            complete: !self.ranges.is_empty() && self.next().is_none(),
            has_older: self.next().is_some(),
            failed: self.failed,
            waiting: false,
            details: if self.failed {
                self.problem.clone()
            } else {
                String::new()
            },
            has_interior_gap,
            interior_gap_failed: has_interior_gap && self.failed,
            interior_gap_index: if has_interior_gap {
                self.interior_gap_index()
            } else {
                None
            },
        }
    }
    fn cover(&mut self, mut range: Range) {
        let mut result = Vec::new();
        for old in self.ranges.drain(..) {
            if old.end < range.start || range.end < old.start {
                result.push(old);
                continue;
            }
            if old.start < range.start {
                range.start = old.start;
                range.start_cursor = old.start_cursor;
            }
            if old.end > range.end {
                range.end = old.end;
                range.end_cursor = old.end_cursor;
            }
        }
        result.push(range);
        result.sort_by_key(|r| r.start);
        self.ranges = result;
    }
    fn ingest(&mut self, history: &history::History, request: Option<&Request>) {
        if !history.available {
            return;
        }
        if let Some(info) = &history.page {
            let file = identity(&info.start);
            let size = observed_size(&info.end);
            if info.reset || self.file != file || request.is_none() && size < self.size {
                self.replacement_pending |= info.reset;
                self.records.clear();
                self.ranges.clear();
                self.file = file;
                self.failed = false;
                self.generation = self.generation.wrapping_add(1);
                self.syncing = false;
                self.size = 0;
            }
            if self.replacement_pending && history.items.is_empty() {
                return;
            }
            if size > self.size {
                self.failed = false;
                self.retry.reset();
            }
            self.size = self.size.max(size);
            let mut range = Range {
                start: position(&info.start).unwrap_or(0),
                end: position(&info.end).unwrap_or(0),
                start_cursor: info.start.clone(),
                end_cursor: info.end.clone(),
            };
            match request {
                Some(Request::Before(cursor)) => {
                    range.end = position(cursor).unwrap_or(range.end);
                    range.end_cursor = cursor.clone();
                }
                Some(Request::After(cursor)) => {
                    range.start = position(cursor).unwrap_or(range.start);
                    range.start_cursor = cursor.clone();
                }
                None => {}
            }
            self.cover(range);
        }
        if self.replacement_pending && !history.items.is_empty() {
            // A truncate/write can expose an empty intermediate file. Keep
            // displaying the last good rows until the replacement is readable.
            self.visible.clear();
            self.replacement_pending = false;
        }
        for (ordinal, item) in history.items.iter().enumerate() {
            let order = history
                .positions
                .get(&item.id)
                .copied()
                .unwrap_or((ordinal as u64, 0));
            if let Some((old_order, old)) = self.records.get_mut(&item.id) {
                *old_order = (*old_order).min(order);
                if old.as_ref() == item {
                    continue;
                }
                let merged = if matches!(request, Some(Request::Before(_))) {
                    history::merge_item(item, old)
                } else {
                    history::merge_item(old, item)
                };
                if **old != merged {
                    *old = Arc::new(merged);
                }
            } else {
                self.records
                    .insert(item.id.clone(), (order, Arc::new(item.clone())));
            }
        }
    }
    fn presentation(&mut self, latest: Option<&[Item]>) -> Vec<ItemRef> {
        if !self.ranges.is_empty() {
            let mut ordered: Vec<_> = self.records.values().collect();
            ordered.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.id.cmp(&b.1.id)));
            // Retain earlier cached facts if a provider rewrites/compacts its log.
            let mut result: Vec<_> = self
                .visible
                .iter()
                .filter(|m| !self.records.contains_key(&m.id) && !m.id.starts_with("local-"))
                .cloned()
                .collect();
            result.extend(ordered.into_iter().map(|(_, m)| m.clone()));
            if let Some(latest) = latest {
                result.extend(
                    latest
                        .iter()
                        .filter(|m| m.id.starts_with("local-"))
                        .cloned()
                        .map(Arc::new),
                );
            } else {
                result.extend(
                    self.visible
                        .iter()
                        .filter(|m| m.id.starts_with("local-"))
                        .cloned(),
                );
            }
            self.visible = result;
        } else if let Some(latest) = latest {
            if self.visible.is_empty() {
                // A fresh installation has no established cache to retain.
                // Show the ordered latest page while older pages backfill.
                self.visible = latest.iter().cloned().map(Arc::new).collect();
                return self.visible.clone();
            }
            // Legacy unpaged histories merge by stable message identity.
            let pending: BTreeSet<_> = latest
                .iter()
                .filter(|m| m.id.starts_with("local-"))
                .map(|m| m.id.as_str())
                .collect();
            self.visible
                .retain(|m| !m.id.starts_with("local-") || pending.contains(m.id.as_str()));
            let mut index: HashMap<_, _> = self
                .visible
                .iter()
                .enumerate()
                .map(|(i, m)| (m.id.clone(), i))
                .collect();
            for incoming in latest {
                if let Some(&i) = index.get(&incoming.id) {
                    let merged = history::merge_item(&self.visible[i], incoming);
                    if *self.visible[i] != merged {
                        self.visible[i] = Arc::new(merged);
                    }
                } else {
                    index.insert(incoming.id.clone(), self.visible.len());
                    self.visible.push(Arc::new(incoming.clone()));
                }
            }
        }
        self.visible.clone()
    }
}

impl AppCore {
    pub fn conversation_since(&self, context: &str, revision: u64) -> ConversationDelta {
        self.conversation_since_with_context(context, revision).0
    }

    /// Returns the delta alongside the full current conversation and whether a turn
    /// is actively running so FFI can run conversation-level `project_tool_activities`.
    pub fn conversation_since_with_context(
        &self,
        context: &str,
        revision: u64,
    ) -> (ConversationDelta, SharedItems, bool) {
        // A streaming reader needs the journal, not a copy of every session on the host.
        let (current, latest, journal, conversation, turn_active) = {
            let state = lock(&self.state);
            let s = &state.snapshot;
            let active = super::live::tool_turn_active(s.response_activity);
            (
                s.conversation_context(),
                s.conversation_revision,
                s.conversation_journal.clone(),
                s.conversation.clone(),
                active,
            )
        };
        let reset = context != current
            || revision > latest
            || (revision < latest && journal.front().is_none_or(|p| p.revision > revision + 1));
        let edits = if reset {
            vec![ConversationEdit {
                revision: latest,
                at: 0,
                remove: 0,
                items: conversation.as_ref().clone(),
            }]
        } else {
            journal
                .iter()
                .filter(|e| e.revision > revision)
                .cloned()
                .collect()
        };
        (
            ConversationDelta {
                context: current,
                revision: latest,
                reset,
                edits,
            },
            conversation,
            turn_active,
        )
    }
    /// A conversation's provider source: its live agent's, else its saved record's.
    pub(super) fn conversation_reference(&self, key: &ConversationKey) -> Option<AgentSession> {
        let live = {
            let state = lock(&self.state);
            state
                .live
                .get(key)
                .and_then(|live| live.agent.as_ref())
                .and_then(|bound| {
                    state
                        .snapshot
                        .agents
                        .iter()
                        .find(|a| a.terminal_id == bound.terminal)
                })
                .and_then(|agent| agent.agent_session.clone())
        };
        live.or_else(|| {
            self.session_record(&key.host, &key.conversation)
                .and_then(|record| record.reference)
        })
    }
    pub(super) fn present_history(&self, key: &ConversationKey, value: &Arc<history::History>) {
        let reference = self.conversation_reference(key);
        if !value.available {
            if reference.is_some() {
                self.update_live(key, |live| {
                    live.history_status = HistoryStatus {
                        failed: !value.source_pending,
                        waiting: value.source_pending,
                        details: value.problem.clone(),
                        ..HistoryStatus::default()
                    };
                });
            }
            return;
        }
        if reference
            .as_ref()
            .is_some_and(|r| ConversationKey::history_key(r) != value.key)
        {
            return;
        }
        let scope = key.history_scope(reference.as_ref());
        let current = self.read_live(key, |live| {
            let unchanged = live
                .history
                .as_ref()
                .is_some_and(|old| Arc::ptr_eq(old, value))
                && live.transcript.scope == scope;
            let status = live.transcript.status();
            (unchanged, status != live.history_status, status)
        });
        match current {
            None | Some((true, false, _)) => {}
            Some((true, true, status)) => {
                self.update_live(key, |live| live.history_status = status);
            }
            Some((false, ..)) => {
                let needs_gap_drain = self
                    .update_live(key, |live| {
                        let shown = live.base_conversation.clone();
                        live.transcript.select(&scope, &shown);
                        // Contiguous empty follow pages still extend covered byte ranges so
                        // non-display records never create phantom interior gaps (P3).
                        let contiguous_empty = value.items.is_empty()
                            && value.page.as_ref().is_some_and(|p| {
                                !p.reset
                                    && !live.transcript.ranges.is_empty()
                                    && identity(&p.start) == live.transcript.file
                                    && position(&p.start).is_some_and(|s| s <= live.transcript.size)
                                    && observed_size(&p.end) >= live.transcript.size
                            });
                        // An empty transient read never erases the established conversation.
                        if !value.items.is_empty()
                            || shown.is_empty()
                            || contiguous_empty
                            || value.page.as_ref().is_some_and(|p| p.reset)
                        {
                            live.transcript.ingest(value, None);
                        }
                        let present = live.transcript.presentation(Some(&value.items));
                        // Retire preserved streamed items only once persisted history actually
                        // confirms each message identity and text completeness via one-shot matching (B-C11/B-5).
                        if live.clear_streamed_after_sync {
                            let no_reserved = std::collections::HashSet::new();
                            super::live::retire_confirmed_streamed(
                                &mut live.streamed,
                                &present,
                                &mut live.consumed_stream_echo_ids,
                                &no_reserved,
                            );
                            if live.streamed.is_empty() {
                                live.clear_streamed_after_sync = false;
                                live.streamed_through = None;
                            }
                        }
                        live.history_status = live.transcript.status();
                        // A reset invalidates the old ranges once. A later successful
                        // revalidation of this same page must keep any user backfill.
                        let mut saved = value.clone();
                        if value.page.as_ref().is_some_and(|page| page.reset) {
                            Arc::make_mut(&mut saved).page.as_mut().unwrap().reset = false;
                        }
                        live.history = Some(saved);
                        live.history_resume = None;
                        live.publish_conversation(present, true);
                        live.transcript.has_interior_gap()
                    })
                    .unwrap_or(false);
                if needs_gap_drain {
                    self.request_history_page(key);
                }
            }
        }
    }

    /// A viewport requests exactly one earlier page. The opaque context also
    /// rejects gestures dispatched just as a host or conversation changed.
    pub async fn load_older_history(self: &Arc<Self>, context: String) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            if let Some(key) = core.selected().filter(|k| k.context() == context) {
                core.request_history_page(&key);
            }
            Ok(())
        })
        .await
    }
    pub(super) fn request_history_page(&self, key: &ConversationKey) {
        if !self.observer.history_visible() || self.connection().is_err() {
            return;
        }
        let Some(reference) = self.conversation_reference(key) else {
            return;
        };
        if !providers::registered(&reference.agent) {
            return;
        }
        let scope = key.history_scope(Some(&reference));
        if self.read_live(key, |live| live.sync_ready(&scope)) != Some(true) {
            return;
        }
        let weak = self.self_weak.clone();
        self.update_live(key, |live| {
            if !live.sync_ready(&scope) {
                return;
            }
            live.transcript.failed = false;
            live.transcript.syncing = true;
            live.history_status = live.transcript.status();
            let token = live.transcript.generation;
            live.sync_job = Some(tokio::spawn(sync_history(
                weak,
                key.clone(),
                scope.clone(),
                token,
                reference,
            )));
        });
    }
    pub async fn retry_history(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let Some(key) = core.selected() else {
                return Ok(());
            };
            let retry_page = core.update_live(&key, |live| {
                let retry_page = live.transcript.failed || live.transcript.has_interior_gap();
                live.transcript.reset_retry();
                live.history_status.failed = false;
                live.history_status.interior_gap_failed = false;
                if !retry_page {
                    live.history = None;
                    live.history_resume = None;
                    live.history_wake.notify_one();
                }
                retry_page
            });
            if retry_page == Some(true) {
                core.request_history_page(&key);
            }
            Ok(())
        })
        .await
    }
}

/// Manual `Before` backfill fetches one page per gesture.
/// Interior `After` gaps auto-drain until contiguous (bounded burst + bounded retry),
/// exposing `interior_gap_failed` + `interior_gap_index` if unrecoverable (M2).
async fn sync_history(
    weak: std::sync::Weak<AppCore>,
    key: ConversationKey,
    scope: String,
    token: u64,
    reference: AgentSession,
) {
    const MAX_INTERIOR_DRAIN_PAGES: usize = 32;
    const MAX_INTERIOR_RETRIES: usize = 3;

    let mut pages_drained = 0usize;
    let mut consecutive_failures = 0usize;

    loop {
        let Some(core) = weak.upgrade() else { return };
        let generation = core.generation.load(Ordering::SeqCst);
        let request = core
            .read_live(&key, |live| {
                let transcript = &live.transcript;
                if transcript.scope != scope || transcript.generation != token {
                    return None;
                }
                transcript.next()
            })
            .flatten();
        let Some(request) = request else { return };
        let is_interior_gap = request.newer();
        let Ok(connection) = core.connection() else {
            core.update_live(&key, |live| {
                if live.transcript.scope == scope && live.transcript.generation == token {
                    live.transcript.syncing = false;
                    live.transcript.failed = true;
                    live.transcript.problem = "not connected".into();
                    live.history_status = live.transcript.status();
                }
            });
            return;
        };
        let cwd = core
            .session_record(&key.host, &key.conversation)
            .and_then(|record| record.cwd);
        let page = history::older_page_with_cwd(
            &connection.ssh,
            &reference,
            request.cursor(),
            request.newer(),
            cwd.as_deref(),
        )
        .await;
        if core.generation.load(Ordering::SeqCst) != generation {
            return;
        }
        let progress = core
            .update_live(&key, |live| {
                live.ingest_page(&scope, token, &request, &page)
            })
            .flatten();
        match progress {
            None => return,
            Some(true) => {
                consecutive_failures = 0;
                pages_drained += 1;
                let _ = core.record_history(&connection, &key).await;
                let _ = core.flush_history_caches(true);
                if !is_interior_gap {
                    return;
                }
                let still_gapped = core
                    .read_live(&key, |live| {
                        live.transcript.scope == scope
                            && live.transcript.generation == token
                            && live.transcript.has_interior_gap()
                    })
                    .unwrap_or(false);
                if !still_gapped {
                    return;
                }
                if pages_drained >= MAX_INTERIOR_DRAIN_PAGES {
                    // Surface unrecoverable / oversized interior gap so clients render
                    // "部分消息未加载 · 重试" instead of stalling silently (B-6).
                    core.update_live(&key, |live| {
                        if live.transcript.scope == scope && live.transcript.generation == token {
                            live.transcript.syncing = false;
                            live.transcript.failed = true;
                            live.transcript.problem =
                                "interior gap exceeded auto-drain limit".into();
                            live.history_status = live.transcript.status();
                        }
                    });
                    return;
                }
                core.update_live(&key, |live| {
                    if live.transcript.scope == scope && live.transcript.generation == token {
                        live.transcript.syncing = true;
                        live.history_status = live.transcript.status();
                    }
                });
            }
            Some(false) => {
                if !is_interior_gap || consecutive_failures >= MAX_INTERIOR_RETRIES {
                    return;
                }
                consecutive_failures += 1;
                let delay = Duration::from_millis(250u64 << (consecutive_failures - 1));
                core.update_live(&key, |live| {
                    if live.transcript.scope == scope && live.transcript.generation == token {
                        // Keep loading indicator while bounded auto-retries run.
                        live.transcript.syncing = true;
                        live.transcript.failed = false;
                        live.history_status = live.transcript.status();
                    }
                });
                drop(core);
                tokio::time::sleep(delay).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn history_read_retry_is_bounded_and_manual_retry_can_reset_it() {
        let now = Instant::now();
        let mut retry = ReadRetry::default();
        for delay in [2, 4, 8, 16, 30, 30] {
            retry.failed(now);
            assert!(!retry.ready(now + Duration::from_secs(delay - 1)));
            assert!(retry.ready(now + Duration::from_secs(delay)));
        }
        retry.reset();
        assert!(retry.ready(now));
    }

    #[test]
    fn pending_source_and_transport_failure_keep_the_existing_conversation() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let mut record = kite_agent::sessions::Record::draft(
            "session".into(),
            "codex".into(),
            String::new(),
            None,
            0,
        );
        record.reference = Some(AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "thread".into(),
        });
        core.install_catalog(
            "host",
            &kite_agent::sessions::Catalog {
                revision: 1,
                now_ms: 0,
                sessions: vec![record],
            },
        )
        .unwrap();
        let key = ConversationKey::new("host", "session");
        select(&core, &key);
        fill(&core, &key, vec![message(0)]);
        let before = core.snapshot().conversation;
        core.present_history(
            &key,
            &Arc::new(history::History {
                source_pending: true,
                ..Default::default()
            }),
        );
        let pending = core.snapshot();
        assert!(pending.history_status.waiting);
        assert!(!pending.history_status.failed);
        assert!(Arc::ptr_eq(&before, &pending.conversation));
        core.present_history(
            &key,
            &Arc::new(history::History {
                problem: "history request timed out".into(),
                ..Default::default()
            }),
        );
        let failed = core.snapshot();
        assert!(failed.history_status.failed);
        assert!(!failed.history_status.waiting);
        assert_eq!(failed.history_status.details, "history request timed out");
        assert!(Arc::ptr_eq(&before, &failed.conversation));
    }
    fn select(core: &AppCore, key: &ConversationKey) {
        core.select(Some(key.clone()), |s| {
            s.selected_host = Some(key.host.clone());
        });
    }
    fn fill(core: &AppCore, key: &ConversationKey, messages: Vec<Item>) {
        core.update_live(key, |live| {
            live.replace_conversation(messages.into_iter().map(Arc::new).collect(), true);
        });
    }
    fn message(i: usize) -> Item {
        Item::new(
            format!("message-{i}"),
            Role::Assistant,
            vec![Block::Text(format!("record {i}"))],
        )
    }
    fn page(start: usize, end: usize, total: usize) -> history::History {
        let cursor = |p: usize| format!("1:2:{p}:{total}");
        history::History {
            key: "source".into(),
            stamp: total.to_string(),
            available: true,
            items: (start..end).map(message).collect(),
            positions: (start..end)
                .map(|i| (format!("message-{i}"), (i as u64, 0)))
                .collect(),
            page: Some(history::Page {
                start: cursor(start),
                end: cursor(end),
                has_older: start > 0,
                has_newer: end < total,
                ..Default::default()
            }),
            ..Default::default()
        }
    }
    fn tool(i: usize, name: &str) -> Item {
        Item::new(
            format!("message-{i}"),
            Role::Tool,
            vec![Block::Tool(kite_agent::Tool {
                name: name.into(),
                complete: true,
                ..Default::default()
            })],
        )
    }

    fn stage(core: &AppCore, key: &ConversationKey, id: &str, mut item: Item) {
        item.id = id.into();
        core.update_live(key, |live| {
            live.stage_pending(PendingItem::new(
                item,
                live.conversation.iter().map(|m| m.id.clone()).collect(),
            ));
        });
    }

    fn visible_ids(core: &AppCore) -> Vec<String> {
        core.snapshot()
            .conversation
            .iter()
            .map(|m| m.id.clone())
            .collect()
    }

    fn backfill(core: &AppCore, key: &ConversationKey, page: &history::History) {
        core.update_live(key, |live| {
            let request = live.transcript.next().unwrap();
            let generation = live.transcript.generation;
            assert_eq!(
                live.ingest_page(&key.context(), generation, &request, page),
                Some(true)
            );
        });
    }

    fn stage_budget_answer(core: &AppCore, key: &ConversationKey) -> history::History {
        core.present_history(key, &Arc::new(page(0, 1, 1)));
        let mut answer = page(2, 3, 3);
        answer.items[0] = Item::new(
            "message-2".into(),
            Role::User,
            vec![Block::QuestionReply(kite_agent::QuestionReply {
                id: r#"["request_user_input_async","message-1",0]"#.into(),
                question: "Test budget?".into(),
                answer: "$1".into(),
            })],
        );
        stage(core, key, "local-question-budget", answer.items[0].clone());
        let mut call = page(1, 2, 2);
        call.items[0] = tool(1, "request_user_input_async");
        core.present_history(key, &Arc::new(call));
        answer
    }

    #[test]
    fn answered_question_stays_before_new_messages_while_its_history_page_is_missing() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let answer = stage_budget_answer(&core, &key);
        let mut latest = page(3, 6, 6);
        latest.items[0] = tool(3, "exec");
        latest.items[2].role = Role::User;
        core.present_history(&key, &Arc::new(latest));
        let revision = core.snapshot().conversation_revision;
        assert_eq!(
            visible_ids(&core),
            [
                "message-0",
                "message-1",
                "local-question-budget",
                "message-3",
                "message-4",
                "message-5"
            ]
        );
        backfill(&core, &key, &answer);
        let delta = core.conversation_since(&key.context(), revision);
        assert_eq!(delta.edits.len(), 1);
        assert_eq!(delta.edits[0].at, 2);
        assert_eq!(delta.edits[0].remove, 1);
        assert_eq!(delta.edits[0].items.len(), 1);
        assert_eq!(delta.edits[0].items[0].id, "message-2");
    }

    #[test]
    fn reset_keeps_the_unconfirmed_answer_before_surviving_progress_and_later_echoes() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let answer = stage_budget_answer(&core, &key);
        let mut latest = page(3, 6, 6);
        latest.items[0] = tool(3, "exec");
        latest.items[2].role = Role::User;
        stage(&core, &key, "local-followup", latest.items[2].clone());
        core.present_history(&key, &Arc::new(latest.clone()));
        assert_eq!(
            visible_ids(&core)[2..],
            [
                "local-question-budget",
                "message-3",
                "message-4",
                "message-5"
            ]
        );
        latest.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(latest));
        assert_eq!(
            visible_ids(&core),
            [
                "local-question-budget",
                "message-3",
                "message-4",
                "message-5"
            ]
        );
        backfill(&core, &key, &answer);
        assert_eq!(
            visible_ids(&core),
            ["message-2", "message-3", "message-4", "message-5"]
        );
    }

    #[test]
    fn reset_cannot_reuse_a_consumed_echo_for_an_identical_second_input() {
        for echo_returns_by_backfill in [false, true] {
            let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
            let key = ConversationKey::new("host", "chat");
            select(&core, &key);
            core.present_history(&key, &Arc::new(page(0, 1, 1)));
            let mut first = page(0, 2, 2);
            first.items[1].role = Role::User;
            for id in ["local-first", "local-second"] {
                stage(&core, &key, id, first.items[1].clone());
            }
            core.present_history(&key, &Arc::new(first.clone()));
            let expected = ["message-0", "message-1", "local-second"];
            assert_eq!(visible_ids(&core), expected);
            if echo_returns_by_backfill {
                let mut window = page(2, 3, 3);
                core.present_history(&key, &Arc::new(window.clone()));
                window.page.as_mut().unwrap().reset = true;
                core.present_history(&key, &Arc::new(window));
                assert_eq!(visible_ids(&core), ["local-second", "message-2"]);
                backfill(&core, &key, &first);
                assert_eq!(
                    visible_ids(&core),
                    ["message-0", "message-1", "local-second", "message-2"]
                );
            } else {
                first.page.as_mut().unwrap().reset = true;
                core.present_history(&key, &Arc::new(first.clone()));
                assert_eq!(visible_ids(&core), expected);
            }
            let at = if echo_returns_by_backfill { 3 } else { 2 };
            let mut second = page(at, at + 1, at + 1);
            second.items[0].role = Role::User;
            second.items[0].blocks = first.items[1].blocks.clone();
            core.present_history(&key, &Arc::new(second));
            assert_eq!(
                visible_ids(&core),
                (0..=at).map(|i| format!("message-{i}")).collect::<Vec<_>>()
            );
        }
    }

    #[test]
    fn a_new_send_after_reset_cannot_claim_an_evicted_echo_from_an_older_page() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let sent_page = |start: usize, end, total| {
            let mut history = page(start, end, total);
            for (i, item) in history.items.iter_mut().enumerate() {
                if start + i < 32 {
                    item.role = Role::User;
                }
            }
            history
        };
        for i in 0..32 {
            let echo = sent_page(i, i + 1, i + 1);
            stage(&core, &key, &format!("local-{i}"), echo.items[0].clone());
            core.present_history(&key, &Arc::new(echo));
        }
        core.present_history(&key, &Arc::new(page(32, 65, 65)));
        let mut window = sent_page(1, 65, 65);
        window.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(window));
        let first = sent_page(0, 1, 65);
        stage(&core, &key, "local-new", first.items[0].clone());
        assert_eq!(visible_ids(&core).last().unwrap(), "local-new");
        backfill(&core, &key, &first);
        let ids = visible_ids(&core);
        assert_eq!(ids.len(), 66);
        assert_eq!(ids[0], "message-0");
        assert_eq!(ids[65], "local-new");
        let mut echo = page(65, 66, 66);
        echo.items[0].role = Role::User;
        echo.items[0].blocks = first.items[0].blocks.clone();
        core.present_history(&key, &Arc::new(echo));
        assert_eq!(
            visible_ids(&core),
            (0..66).map(|i| format!("message-{i}")).collect::<Vec<_>>()
        );
    }

    #[test]
    fn reset_does_not_append_an_already_acknowledged_answer_to_the_new_window() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let answer = Arc::new(stage_budget_answer(&core, &key));
        core.present_history(&key, &answer);
        assert_eq!(core.snapshot().conversation[2].id, "message-2");
        let mut latest = page(3, 5, 5);
        latest.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(latest));
        assert_eq!(visible_ids(&core), ["message-3", "message-4"]);
        backfill(&core, &key, &answer);
        let snapshot = core.snapshot();
        assert_eq!(snapshot.conversation.len(), 3);
        assert_eq!(snapshot.conversation[0].id, "message-2");
    }

    #[test]
    fn reset_never_replays_old_progress_after_a_later_item_in_the_same_turn() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let stream = |i| kite_agent::interaction::StreamedMessage {
            id: format!("message-{i}"),
            text: format!("record {i}"),
            intermediate: true,
            turn: 1,
            active: false,
            ..Default::default()
        };
        core.update_live(&key, |live| {
            live.apply_streamed(vec![stream(0), stream(1), stream(3)])
        });
        let mut latest = page(1, 2, 2);
        latest.items[0].intermediate = true;
        core.present_history(&key, &Arc::new(latest));
        // A late subscriber can receive the whole stream but only a recent page.
        assert_eq!(visible_ids(&core), ["message-1", "message-3"]);

        // The next window contains only a tool. Neither old message may
        // appear beneath that tool, even when the stream grows again.
        let mut window = page(2, 3, 3);
        window.items[0] = tool(2, "exec");
        window.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(window));
        core.update_live(&key, |live| {
            live.apply_streamed(vec![stream(0), stream(1), stream(3), stream(4)])
        });
        assert_eq!(visible_ids(&core), ["message-2", "message-3", "message-4"]);
    }

    #[test]
    fn reset_replaces_old_rows_and_discards_coverage_before_paging() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        core.present_history(&key, &Arc::new(page(0, 100, 100)));
        let mut empty = page(0, 0, 0);
        empty.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(empty));
        assert_eq!(core.snapshot().conversation.len(), 100);
        core.present_history(&key, &Arc::new(page(100, 164, 164)));
        let snapshot = core.snapshot();
        assert!(snapshot.history_status.has_older);
        assert_eq!(snapshot.conversation.len(), 64);
        assert_eq!(snapshot.conversation[0].id, "message-100");
        core.update_live(&key, |live| {
            let request = live.transcript.next().unwrap();
            assert_eq!(position(request.cursor()), Some(100));
            let generation = live.transcript.generation;
            assert_eq!(
                live.ingest_page(&key.context(), generation, &request, &page(0, 100, 164)),
                Some(true)
            );
            assert!(live.transcript.status().complete);
            assert!(!live.history.as_ref().unwrap().page.as_ref().unwrap().reset);
        });
        assert_eq!(core.snapshot().conversation.len(), 164);
        let mut replaced = page(200, 202, 202);
        replaced.page.as_mut().unwrap().reset = true;
        core.present_history(&key, &Arc::new(replaced));
        assert_eq!(core.snapshot().conversation.len(), 2);
        assert_eq!(core.snapshot().conversation[0].id, "message-200");
        assert!(core.snapshot().history_status.has_older);
        assert_eq!(
            core.read_live(&key, |live| live
                .history
                .as_ref()
                .unwrap()
                .page
                .as_ref()
                .unwrap()
                .reset),
            Some(false)
        );
    }

    #[test]
    fn older_pages_publish_immediately_without_starting_another_request() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let latest = Arc::new(page(150, 200, 200));
        core.present_history(&key, &latest);
        assert_eq!(core.snapshot().conversation.len(), 50);
        assert!(core.snapshot().history_status.has_older);
        assert!(!core.snapshot().history_status.loading);
        core.update_live(&key, |live| {
            assert!(live.sync_job.is_none());
            let req = live.transcript.next().unwrap();
            let token = live.transcript.generation;
            live.transcript.syncing = true;
            let anchor = live.conversation[0].clone();
            assert_eq!(
                live.ingest_page(&key.context(), token, &req, &page(100, 150, 200)),
                Some(true)
            );
            assert!(!live.history_status.loading);
            assert!(live.history_status.has_older);
            assert_eq!(live.conversation.len(), 100);
            assert!(Arc::ptr_eq(&anchor, &live.conversation[50]));
            assert_eq!(live.conversation[0].id, "message-100");
            assert!(live.sync_job.is_none());
            live.transcript.cancel_sync();
            assert!(
                live.ingest_page(&key.context(), token, &req, &page(0, 100, 200))
                    .is_none()
            );
        });
        core.present_history(&key, &Arc::new(page(200, 201, 201)));
        assert_eq!(core.snapshot().conversation.len(), 101);
        assert_eq!(core.snapshot().conversation[100].id, "message-200");
    }
    #[test]
    fn ten_thousand_records_survive_full_sync_following_and_tail_updates() {
        let mut transcript = Transcript::default();
        transcript.select("host/thread", &[]);
        let latest = page(9000, 10000, 10000);
        transcript.ingest(&latest, None);
        let initial = transcript.presentation(Some(&latest.items));
        assert_eq!(initial.len(), 1000);
        assert_eq!(initial[0].id, "message-9000");
        assert!(!transcript.status().complete);
        for start in (0..9000).step_by(1000).rev() {
            let request = transcript.next().unwrap();
            assert!(matches!(request, Request::Before(_)));
            transcript.ingest(&page(start, start + 1000, 10000), Some(&request));
        }
        assert!(transcript.status().complete);
        let all = transcript.presentation(None);
        assert_eq!(all.len(), 10000);
        assert_eq!(all[0].id, "message-0");
        let original = all[5000].clone();
        let new = page(9500, 10010, 10010);
        transcript.ingest(&new, None);
        let all = transcript.presentation(Some(&new.items));
        assert_eq!(all.len(), 10010);
        assert!(Arc::ptr_eq(&original, &all[5000]));
        assert_eq!(all[10009].id, "message-10009");
    }
    #[test]
    fn missing_forward_ranges_are_filled_before_reporting_complete() {
        let mut transcript = Transcript::default();
        transcript.select("host/thread", &[]);
        let first = page(0, 10, 10);
        transcript.ingest(&first, None);
        transcript.presentation(Some(&first.items));
        let latest = page(90, 100, 100);
        transcript.ingest(&latest, None);
        assert!(!transcript.status().complete);
        let request = transcript.next().unwrap();
        assert!(request.newer());
        assert_eq!(position(request.cursor()), Some(10));
        transcript.ingest(&page(10, 90, 100), Some(&request));
        let all = transcript.presentation(None);
        assert!(transcript.status().complete);
        assert_eq!(
            all.iter().map(|m| m.id.clone()).collect::<Vec<_>>(),
            (0..100).map(|i| format!("message-{i}")).collect::<Vec<_>>()
        );
    }
    #[test]
    fn stale_backfill_size_is_not_mistaken_for_truncation_after_an_append() {
        let mut transcript = Transcript::default();
        transcript.select("host/thread", &[]);
        transcript.ingest(&page(900, 1000, 1000), None);
        let request = transcript.next().unwrap();
        let token = transcript.generation;
        transcript.ingest(&page(900, 1010, 1010), None);
        transcript.ingest(&page(800, 900, 1000), Some(&request));
        assert_eq!(transcript.size, 1010);
        assert_eq!(transcript.generation, token);
        assert_eq!(transcript.records.len(), 210);
    }
    #[test]
    fn a_failed_or_empty_read_preserves_cache_and_pending_prompts() {
        let mut transcript = Transcript::default();
        let mut pending = message(42);
        pending.id = "local-pending".into();
        let cached = vec![Arc::new(message(0)), Arc::new(pending)];
        transcript.select("host/thread", &cached);
        transcript.ingest(&history::History::default(), None);
        assert_eq!(transcript.presentation(None), cached);
        let data = page(0, 2, 2);
        transcript.ingest(&data, None);
        let all = transcript.presentation(None);
        assert_eq!(all.len(), 3);
        assert_eq!(all.last().unwrap().id, "local-pending");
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
    fn telemetry_sends_no_messages_and_a_tail_edit_sends_one_record() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "thread");
        select(&core, &key);
        fill(&core, &key, (0..10000).map(message).collect());
        let before = core.snapshot();
        for _ in 0..100 {
            core.update(|s| s.desktop.received += 1);
        }
        let after = core.snapshot();
        assert!(Arc::ptr_eq(&before.conversation, &after.conversation));
        assert_eq!(before.conversation_revision, after.conversation_revision);
        let no_change =
            core.conversation_since(&before.conversation_context(), before.conversation_revision);
        assert!(!no_change.reset && no_change.edits.is_empty());
        core.update_live(&key, |live| {
            let mut records = live.conversation.as_ref().clone();
            let mut tail = message(9999);
            tail.blocks = vec![Block::Text("streamed tail changed".into())];
            records[9999] = Arc::new(tail);
            live.replace_conversation(records, true);
        });
        let changed =
            core.conversation_since(&before.conversation_context(), before.conversation_revision);
        assert!(!changed.reset);
        assert_eq!(changed.edits.len(), 1);
        assert_eq!(changed.edits[0].at, 9999);
        assert_eq!(changed.edits[0].remove, 1);
        assert_eq!(changed.edits[0].items.len(), 1);
    }
    #[test]
    fn context_changes_force_a_complete_reset_instead_of_replaying_another_session() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let (one, two) = (
            ConversationKey::new("host", "one"),
            ConversationKey::new("host", "two"),
        );
        select(&core, &one);
        fill(&core, &one, vec![message(1)]);
        let before = core.snapshot();
        select(&core, &two);
        fill(&core, &two, vec![message(2)]);
        let delta =
            core.conversation_since(&before.conversation_context(), before.conversation_revision);
        assert!(delta.reset);
        assert_eq!(delta.edits[0].items[0].id, "message-2");
    }

    #[test]
    fn contiguous_empty_follow_page_keeps_ranges_continuous_and_gap_marker_reports_index() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);

        // Initial page [0..10)
        core.present_history(&key, &Arc::new(page(0, 10, 10)));
        assert!(core.snapshot().history_status.complete);
        assert!(!core.snapshot().history_status.has_older);

        // Contiguous empty non-display follow page [10..20) (items empty, !reset)
        let mut empty_follow = page(10, 20, 20);
        empty_follow.items.clear();
        empty_follow.positions.clear();
        core.present_history(&key, &Arc::new(empty_follow));
        assert!(core.snapshot().history_status.complete);
        assert!(!core.snapshot().history_status.has_older);
        assert!(!core.snapshot().history_status.has_interior_gap);
        assert_eq!(core.snapshot().conversation.len(), 10);

        // Now a gapped follow page [40..45) leaves an interior gap [20..40).
        core.present_history(&key, &Arc::new(page(40, 45, 45)));
        let status = core.snapshot().history_status;
        assert!(status.has_interior_gap);
        assert_eq!(status.interior_gap_index, Some(10));

        // Simulate unrecoverable After page failure -> exposes interior_gap_failed.
        core.update_live(&key, |live| {
            let req = live.transcript.next().unwrap();
            let generation = live.transcript.generation;
            let failed_page = history::History {
                problem: "network down".into(),
                ..Default::default()
            };
            assert_eq!(
                live.ingest_page(&key.context(), generation, &req, &failed_page),
                Some(false)
            );
        });
        let failed = core.snapshot().history_status;
        assert!(failed.has_interior_gap);
        assert!(failed.interior_gap_failed);
        assert_eq!(failed.interior_gap_index, Some(10));
    }

    #[test]
    fn unbind_preserves_completed_streamed_items_until_one_post_unbind_sync() {
        use kite_agent::interaction::StreamedMessage;
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        core.present_history(&key, &Arc::new(page(0, 1, 1)));
        core.update_live(&key, |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-final".into(),
                text: "Final streamed answer".into(),
                intermediate: false,
                turn: 1,
                active: true,
                ..Default::default()
            }]);
        });
        assert_eq!(visible_ids(&core), ["message-0", "m-final"]);

        // Simulate agent exit / unbind(None) (B-C11).
        core.update_live(&key, |live| {
            live.bind(None, false);
        });
        // Streamed item stays visible (marked inactive) until post-unbind history sync lands!
        assert_eq!(visible_ids(&core), ["message-0", "m-final"]);
        assert_eq!(
            core.read_live(&key, |live| live.clear_streamed_after_sync),
            Some(true)
        );

        // Once post-unbind sync succeeds, persisted history takes over and clears preserved stream.
        let mut synced = page(0, 2, 2);
        synced.items[1] = Item::new(
            "m-final".into(),
            Role::Assistant,
            vec![Block::Text("Final streamed answer".into())],
        );
        synced.positions.insert("m-final".into(), (1, 0));
        core.present_history(&key, &Arc::new(synced));
        assert_eq!(visible_ids(&core), ["message-0", "m-final"]);
        assert_eq!(
            core.read_live(&key, |live| (
                live.clear_streamed_after_sync,
                live.streamed.is_empty()
            )),
            Some((false, true))
        );
    }

    #[test]
    fn incomplete_tool_transitions_to_interrupted_on_waiting_to_idle_and_unbind() {
        use kite_agent::{Tool, ToolPhase, project_tool_activities};
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        let mut h = page(0, 1, 1);
        h.items[0] = Item::new(
            "call-1".into(),
            Role::Tool,
            vec![Block::Tool(Tool {
                name: "Bash".into(),
                arguments: r#"{"command":"cargo test -p kite-app"}"#.into(),
                output: String::new(),
                complete: false,
                failed: false,
                computer: false,
                ..Default::default()
            })],
        );
        h.positions.clear();
        h.positions.insert("call-1".into(), (0, 0));
        core.present_history(&key, &Arc::new(h));

        // Case (a): Tool -> Waiting -> Idle must emit a targeted edit and flip Running -> Interrupted.
        core.update_live(&key, |live| {
            live.set_response_activity(ResponseActivity::Tool)
        });
        let snap_tool = core.snapshot();
        let (_, conv_tool, active_tool) =
            core.conversation_since_with_context(&snap_tool.conversation_context(), 0);
        assert!(active_tool);
        let raw_tool: Vec<Item> = conv_tool.iter().map(|i| i.as_ref().clone()).collect();
        assert_eq!(
            project_tool_activities(&raw_tool, active_tool)["call-1"].phase,
            ToolPhase::Running
        );

        core.update_live(&key, |live| {
            live.set_response_activity(ResponseActivity::Waiting)
        });
        let snap_wait = core.snapshot();
        let (_, _, active_wait) = core.conversation_since_with_context(
            &snap_wait.conversation_context(),
            snap_wait.conversation_revision,
        );
        assert!(active_wait);

        core.update_live(&key, |live| {
            live.set_response_activity(ResponseActivity::Idle)
        });
        let snap_idle = core.snapshot();
        assert!(
            snap_idle.conversation_revision > snap_wait.conversation_revision,
            "Waiting -> Idle with incomplete tool must bump conversation_revision"
        );
        let (delta, conv_idle, active_idle) = core.conversation_since_with_context(
            &snap_wait.conversation_context(),
            snap_wait.conversation_revision,
        );
        assert!(!delta.reset);
        assert_eq!(delta.edits.len(), 1);
        assert!(!active_idle);
        let raw_idle: Vec<Item> = conv_idle.iter().map(|i| i.as_ref().clone()).collect();
        assert_eq!(
            project_tool_activities(&raw_idle, active_idle)["call-1"].phase,
            ToolPhase::Interrupted
        );

        // Case (b): Tool -> bind(None, false) (agent exit/unbind) must also bump revision and flip to Interrupted.
        core.update_live(&key, |live| {
            live.set_response_activity(ResponseActivity::Tool)
        });
        let snap_before_unbind = core.snapshot();
        core.update_live(&key, |live| live.bind(None, false));
        let snap_after_unbind = core.snapshot();
        assert!(
            snap_after_unbind.conversation_revision > snap_before_unbind.conversation_revision,
            "bind(None) with incomplete tool must bump conversation_revision"
        );
        let (delta_unbind, conv_unbind, active_unbind) = core.conversation_since_with_context(
            &snap_before_unbind.conversation_context(),
            snap_before_unbind.conversation_revision,
        );
        assert!(!delta_unbind.reset);
        assert!(!delta_unbind.edits.is_empty());
        assert!(!active_unbind);
        let raw_unbind: Vec<Item> = conv_unbind.iter().map(|i| i.as_ref().clone()).collect();
        assert_eq!(
            project_tool_activities(&raw_unbind, active_unbind)["call-1"].phase,
            ToolPhase::Interrupted
        );
    }

    #[test]
    fn unbind_and_rebind_preserve_unconfirmed_streamed_items_across_metadata_page() {
        use kite_agent::interaction::StreamedMessage;
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        core.present_history(&key, &Arc::new(page(0, 1, 1)));
        core.update_live(&key, |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-final".into(),
                text: "Final unpersisted answer".into(),
                intermediate: false,
                turn: 1,
                active: true,
                ..Default::default()
            }]);
        });
        assert_eq!(visible_ids(&core), ["message-0", "m-final"]);

        // B-5: Unbind followed by metadata/tool-only page must NOT drop m-final!
        core.update_live(&key, |live| live.bind(None, false));
        let mut meta_only = page(0, 2, 2);
        meta_only.items[1] = Item::new(
            "tool-meta".into(),
            Role::Tool,
            vec![Block::Tool(kite_agent::Tool {
                name: "Bash".into(),
                complete: true,
                ..Default::default()
            })],
        );
        meta_only.positions.insert("tool-meta".into(), (1, 0));
        core.present_history(&key, &Arc::new(meta_only));
        assert!(
            visible_ids(&core).contains(&"m-final".to_string()),
            "metadata-only sync must keep unconfirmed streamed reply m-final"
        );
        assert_eq!(
            core.read_live(&key, |live| live.clear_streamed_after_sync),
            Some(true)
        );

        // B-5: Rebinding to the same conversation/unknown thread keeps m-final visible too!
        core.update_live(&key, |live| {
            let agent = Agent {
                terminal_id: "term-2".into(),
                name: None,
                agent: Some("codex".into()),
                title: None,
                agent_status: "idle".into(),
                workspace_id: "w".into(),
                tab_id: "t".into(),
                pane_id: "term-2".into(),
                cwd: None,
                revision: 1,
                launch_pending: false,
                interactive_ready: true,
                state_change_seq: 1,
                agent_session: None,
                subagents: None,
                subagents_error: false,
            };
            live.bind(Some(super::live::AgentBinding::new("host", &agent)), false);
        });
        assert!(
            visible_ids(&core).contains(&"m-final".to_string()),
            "rebind must retain unconfirmed streamed reply m-final"
        );

        // Once persisted history finally includes m-final completely, clear preserved stream.
        let mut persisted = page(0, 3, 3);
        persisted.items[1] = Item::new(
            "tool-meta".into(),
            Role::Tool,
            vec![Block::Tool(kite_agent::Tool {
                name: "Bash".into(),
                complete: true,
                ..Default::default()
            })],
        );
        persisted.items[2] = Item::new(
            "m-final".into(),
            Role::Assistant,
            vec![Block::Text("Final unpersisted answer".into())],
        );
        persisted.positions.insert("tool-meta".into(), (1, 0));
        persisted.positions.insert("m-final".into(), (2, 0));
        core.present_history(&key, &Arc::new(persisted));
        assert_eq!(
            core.read_live(&key, |live| (
                live.clear_streamed_after_sync,
                live.streamed.is_empty()
            )),
            Some((false, true))
        );
    }

    #[test]
    fn b5_rebind_new_stream_preserves_m_final_and_duplicate_text_retires_one_for_one() {
        use kite_agent::interaction::{RuntimeState, StreamedMessage};
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        core.present_history(&key, &Arc::new(page(0, 1, 1)));
        core.update_live(&key, |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-final".into(),
                text: "Final unpersisted answer".into(),
                intermediate: false,
                turn: 1,
                active: true,
                ..Default::default()
            }]);
            live.bind(None, false);
        });

        // Fresh RuntimeState arrives with `m-next` BEFORE history has persisted `m-final`:
        // `route()` must preserve `m-final` alongside `m-next`!
        let mut rt = RuntimeState::default();
        rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": {
                    "threadId": "thread-1",
                    "item": { "id": "m-next", "type": "agentMessage", "text": "Next reply" }
                }
            }),
            "thread-1",
        );
        core.update_live(&key, |live| live.route(&rt));
        let ids = visible_ids(&core);
        assert!(
            ids.contains(&"m-final".to_string()) && ids.contains(&"m-next".to_string()),
            "route(m-next) must preserve unconfirmed m-final; got {ids:?}"
        );

        // Two distinct streamed replies with identical text meet ONE anonymous persisted record:
        // end-to-end across present_history (twice) and route(m-next), `anon-1` may retire `dup-1`
        // while `dup-2` MUST remain visible in the published conversation until a second record arrives (B-5).
        let dup_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let dup_key = ConversationKey::new("host", "dup-chat");
        select(&dup_core, &dup_key);
        dup_core.present_history(&dup_key, &Arc::new(page(0, 1, 1)));
        dup_core.update_live(&dup_key, |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "dup-1".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 2,
                    active: true,
                    ..Default::default()
                },
                StreamedMessage {
                    id: "dup-2".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 3,
                    active: true,
                    ..Default::default()
                },
            ]);
            live.bind(None, false);
        });
        let mut one_anon = page(0, 2, 2);
        one_anon.items[1] = Item::new(
            "anon-1".into(),
            Role::Assistant,
            vec![Block::Text("Done.".into())],
        );
        one_anon.positions.insert("anon-1".into(), (1, 0));
        dup_core.present_history(&dup_key, &Arc::new(one_anon.clone()));
        let after_first = visible_ids(&dup_core);
        assert!(
            after_first.contains(&"anon-1".to_string())
                && after_first.contains(&"dup-2".to_string()),
            "after 1st sync, anon-1 must retire only dup-1 leaving dup-2 visible; got {after_first:?}"
        );
        // Repeating the identical sync must NOT consume anon-1 a second time.
        dup_core.present_history(&dup_key, &Arc::new(one_anon));
        let after_second = visible_ids(&dup_core);
        assert!(
            after_second.contains(&"anon-1".to_string())
                && after_second.contains(&"dup-2".to_string()),
            "after repeated sync, dup-2 must stay visible; got {after_second:?}"
        );
        // Routing a new live runtime message before the second persisted record arrives keeps dup-2 too.
        dup_core.update_live(&dup_key, |live| live.route(&rt));
        let after_route = visible_ids(&dup_core);
        assert!(
            after_route.contains(&"anon-1".to_string())
                && after_route.contains(&"dup-2".to_string())
                && after_route.contains(&"m-next".to_string()),
            "after route(m-next), dup-2 must stay visible; got {after_route:?}"
        );
        // Only once a second matching persisted record arrives is dup-2 retired.
        let mut two_anon = page(0, 3, 3);
        two_anon.items[1] = Item::new(
            "anon-1".into(),
            Role::Assistant,
            vec![Block::Text("Done.".into())],
        );
        two_anon.items[2] = Item::new(
            "anon-2".into(),
            Role::Assistant,
            vec![Block::Text("Done.".into())],
        );
        two_anon.positions.insert("anon-1".into(), (1, 0));
        two_anon.positions.insert("anon-2".into(), (2, 0));
        dup_core.present_history(&dup_key, &Arc::new(two_anon));
        let after_two = visible_ids(&dup_core);
        assert!(
            after_two.contains(&"anon-1".to_string())
                && after_two.contains(&"anon-2".to_string())
                && !after_two.contains(&"dup-1".to_string())
                && !after_two.contains(&"dup-2".to_string()),
            "two persisted records must retire both dup-1 and dup-2; got {after_two:?}"
        );

        // B-5 Round 4: exact-ID persisted `dup-1` (same text "Done.") retiring streamed `dup-1`
        // must ALSO be excluded from subsequent fingerprint matching so streamed `dup-2` stays visible!
        let exact_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let exact_key = ConversationKey::new("host", "exact-dup-chat");
        select(&exact_core, &exact_key);
        exact_core.present_history(&exact_key, &Arc::new(page(0, 1, 1)));
        exact_core.update_live(&exact_key, |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "dup-1".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 2,
                    active: true,
                    ..Default::default()
                },
                StreamedMessage {
                    id: "dup-2".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 3,
                    active: true,
                    ..Default::default()
                },
            ]);
            live.bind(None, false);
        });
        let mut exact_one = page(0, 2, 2);
        exact_one.items[1] = Item::new(
            "dup-1".into(),
            Role::Assistant,
            vec![Block::Text("Done.".into())],
        );
        exact_one.positions.insert("dup-1".into(), (1, 0));
        exact_core.present_history(&exact_key, &Arc::new(exact_one.clone()));
        let ids1 = visible_ids(&exact_core);
        assert!(
            ids1.contains(&"dup-1".to_string()) && ids1.contains(&"dup-2".to_string()),
            "exact dup-1 retiring dup-1 must keep dup-2 visible; got {ids1:?}"
        );
        exact_core.present_history(&exact_key, &Arc::new(exact_one));
        let ids2 = visible_ids(&exact_core);
        assert!(
            ids2.contains(&"dup-1".to_string()) && ids2.contains(&"dup-2".to_string()),
            "repeated sync with exact dup-1 must keep dup-2 visible; got {ids2:?}"
        );
        exact_core.update_live(&exact_key, |live| live.route(&rt));
        let ids3 = visible_ids(&exact_core);
        assert!(
            ids3.contains(&"dup-1".to_string())
                && ids3.contains(&"dup-2".to_string())
                && ids3.contains(&"m-next".to_string()),
            "route(m-next) after exact dup-1 must keep dup-2 visible; got {ids3:?}"
        );

        // B-8 Round 4: shorter authoritative replacement (`first` -> `FIX` -> `FIX!`) updates visible
        // Core checkpoint immediately through `route()` + `upgrade_live_checkpoint`.
        let rep_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let rep_key = ConversationKey::new("host", "replace-chat");
        select(&rep_core, &rep_key);
        let mut checkpoint_page = page(0, 2, 2);
        checkpoint_page.items[1] = Item::new(
            "m-rep".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        checkpoint_page.positions.insert("m-rep".into(), (1, 0));
        rep_core.present_history(&rep_key, &Arc::new(checkpoint_page));
        let mut rep_rt = RuntimeState::default();
        rep_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-rep", "turn": { "id": "turn-rep" } }
            }),
            "t-rep",
        );
        rep_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-rep", "item": { "id": "m-rep", "type": "agentMessage", "text": "FIX", "replace": true } }
            }),
            "t-rep",
        );
        rep_core.update_live(&rep_key, |live| live.route(&rep_rt));
        assert_eq!(
            rep_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-rep")
                .unwrap()
                .text(),
            "FIX"
        );
        rep_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-rep", "itemId": "m-rep", "delta": "!" }
            }),
            "t-rep",
        );
        rep_core.update_live(&rep_key, |live| live.route(&rep_rt));
        assert_eq!(
            rep_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-rep")
                .unwrap()
                .text(),
            "FIX!"
        );

        // B-5 Round 5 repro 1: history ALREADY contains exact-ID `dup-1` ("Done.") when `bind(None)`
        // preserves `[dup-1, dup-2]`, and the incoming runtime emits ONLY `dup-1` ("Done.").
        // Reserving incoming `dup-1` BEFORE retiring preserved `dup-2` keeps `dup-2` visible!
        let r5_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r5_key = ConversationKey::new("host", "r5-dup-reserve");
        select(&r5_core, &r5_key);
        let mut r5_hist = page(0, 2, 2);
        r5_hist.items[1] = Item::new(
            "dup-1".into(),
            Role::Assistant,
            vec![Block::Text("Done.".into())],
        );
        r5_hist.positions.insert("dup-1".into(), (1, 0));
        r5_core.present_history(&r5_key, &Arc::new(r5_hist));
        r5_core.update_live(&r5_key, |live| {
            live.apply_streamed(vec![
                StreamedMessage {
                    id: "dup-1".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 2,
                    active: true,
                    ..Default::default()
                },
                StreamedMessage {
                    id: "dup-2".into(),
                    text: "Done.".into(),
                    intermediate: false,
                    turn: 3,
                    active: true,
                    ..Default::default()
                },
            ]);
            live.bind(None, false);
        });
        let mut r5_rt = RuntimeState::default();
        r5_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r5", "turn": { "id": "turn-r5" } }
            }),
            "t-r5",
        );
        r5_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-r5", "item": { "id": "dup-1", "type": "agentMessage", "text": "Done." } }
            }),
            "t-r5",
        );
        r5_rt.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t-r5", "item": { "id": "dup-1", "type": "agentMessage", "text": "Done." } }
            }),
            "t-r5",
        );
        r5_core.update_live(&r5_key, |live| live.route(&r5_rt));
        let r5_ids = visible_ids(&r5_core);
        assert!(
            r5_ids.contains(&"dup-1".to_string()) && r5_ids.contains(&"dup-2".to_string()),
            "reserving incoming dup-1 before retiring preserved items must keep dup-2 visible; got {r5_ids:?}"
        );

        // B-5 Round 5 repro 2: empty fresh runtime published via unified `merge_runtime_stream`
        // (used by `!same_watcher`, poll refresh, and interrupt) must NOT wipe preserved unconfirmed items.
        let empty_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let empty_key = ConversationKey::new("host", "r5-empty-fresh");
        select(&empty_core, &empty_key);
        empty_core.present_history(&empty_key, &Arc::new(page(0, 1, 1)));
        empty_core.update_live(&empty_key, |live| {
            live.apply_streamed(vec![StreamedMessage {
                id: "m-final".into(),
                text: "Preserved reply".into(),
                intermediate: false,
                turn: 2,
                active: true,
                ..Default::default()
            }]);
            live.bind(None, false);
            let fresh_empty = RuntimeState::default();
            live.merge_runtime_stream(&fresh_empty);
        });
        assert!(
            visible_ids(&empty_core).contains(&"m-final".to_string()),
            "empty fresh runtime via merge_runtime_stream must preserve unconfirmed m-final"
        );

        // B-8 Round 5/6 repro: stale checkpoint "first" (5 B) -> replace=true grown to 524,288 B
        // (FIX!a...) -> +1 B triggers capped=true, replaced=false -> BEFORE full history arrives,
        // UI MUST keep all 524,288 B (never roll back to "first") -> once 524,289 B persisted history
        // arrives, full 524,289 B history wins!
        let cap_len = 512 * 1024;
        let cap_prefix_text = format!("FIX!{}", "a".repeat(cap_len - 4));
        let full_text = format!("{cap_prefix_text}Z");
        assert_eq!(cap_prefix_text.len(), cap_len);
        assert_eq!(full_text.len(), cap_len + 1);
        let cap_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let cap_key = ConversationKey::new("host", "r5-cap-wins");
        select(&cap_core, &cap_key);
        let mut stale_cap_item = Item::new(
            "m-cap".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        stale_cap_item.stream_revision = Some(1);
        stale_cap_item.stream_final = Some(false);
        let mut stale_cap_page = page(0, 2, 2);
        stale_cap_page.items[1] = stale_cap_item;
        stale_cap_page.positions.insert("m-cap".into(), (1, 0));
        cap_core.present_history(&cap_key, &Arc::new(stale_cap_page));
        let mut cap_rt = RuntimeState::default();
        cap_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-cap", "turn": { "id": "turn-cap" } }
            }),
            "t-cap",
        );
        cap_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-cap", "item": { "id": "m-cap", "type": "agentMessage", "text": "FIX!", "replace": true, "streamRevision": 2, "streamFinal": false } }
            }),
            "t-cap",
        );
        cap_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-cap", "itemId": "m-cap", "streamRevision": 3, "delta": "a".repeat(cap_len - 4) }
            }),
            "t-cap",
        );
        cap_core.update_live(&cap_key, |live| live.route(&cap_rt));
        let snap1 = cap_core
            .snapshot()
            .conversation
            .iter()
            .find(|m| m.id == "m-cap")
            .unwrap()
            .text();
        assert_eq!(snap1.len(), cap_len);
        assert!(snap1.starts_with("FIX!a"));

        // Push 1 more byte to trip `capped = true, replaced = false` BEFORE full history arrives.
        cap_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-cap", "itemId": "m-cap", "streamRevision": 4, "delta": "Z" }
            }),
            "t-cap",
        );
        cap_core.update_live(&cap_key, |live| live.route(&cap_rt));
        let snap2 = cap_core
            .snapshot()
            .conversation
            .iter()
            .find(|m| m.id == "m-cap")
            .unwrap()
            .text();
        assert_eq!(
            snap2.len(),
            cap_len,
            "just-capped replaced message must NOT roll back to stale checkpoint 'first' (B-8)"
        );
        assert!(snap2.starts_with("FIX!a"));

        // Once full 524,289 B persisted history arrives, full history wins.
        let mut full_item = Item::new(
            "m-cap".into(),
            Role::Assistant,
            vec![Block::Text(full_text.clone())],
        );
        full_item.stream_revision = Some(5);
        full_item.stream_final = Some(true);
        let mut full_page = page(0, 2, 2);
        full_page.items[1] = full_item;
        full_page.positions.insert("m-cap".into(), (1, 0));
        cap_core.present_history(&cap_key, &Arc::new(full_page));
        let snap3 = cap_core
            .snapshot()
            .conversation
            .iter()
            .find(|m| m.id == "m-cap")
            .unwrap()
            .text();
        assert_eq!(
            snap3.len(),
            cap_len + 1,
            "524,289 B persisted history must win over 524,288 B capped live stream (B-8)"
        );
        assert_eq!(snap3, full_text);

        // B-5 Round 6 repro: post-unbind stale checkpoint "first" (new Arc) and unrelated
        // runtime frame `route(m-next)` must NOT retire replaced message "FIX!"; only final
        // replaced history ("FIX!") retires it cleanly.
        let post_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let post_key = ConversationKey::new("host", "r6-post-unbind-replace");
        select(&post_core, &post_key);
        let mut post_stale = page(0, 2, 2);
        post_stale.items[1] = Item::new(
            "m-post".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        post_stale.positions.insert("m-post".into(), (1, 0));
        post_core.present_history(&post_key, &Arc::new(post_stale.clone()));
        let mut post_rt = RuntimeState::default();
        post_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-post", "turn": { "id": "turn-post" } }
            }),
            "t-post",
        );
        post_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-post", "item": { "id": "m-post", "type": "agentMessage", "text": "FIX", "replace": true } }
            }),
            "t-post",
        );
        post_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-post", "itemId": "m-post", "delta": "!" }
            }),
            "t-post",
        );
        post_core.update_live(&post_key, |live| {
            live.route(&post_rt);
            live.bind(None, false);
        });
        assert_eq!(
            post_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-post")
                .unwrap()
                .text(),
            "FIX!"
        );
        // Stale checkpoint "first" (new Arc) arrives after bind(None, false): must keep "FIX!".
        post_core.present_history(&post_key, &Arc::new(post_stale));
        assert_eq!(
            post_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-post")
                .unwrap()
                .text(),
            "FIX!",
            "stale checkpoint 'first' must NOT retire replaced 'FIX!' after unbind (B-5)"
        );
        // New runtime emitting only `m-next` before final history arrives: must keep "FIX!" AND show `m-next`.
        post_core.update_live(&post_key, |live| live.route(&rt));
        assert_eq!(
            post_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-post")
                .unwrap()
                .text(),
            "FIX!",
            "route(m-next) must NOT retire replaced 'FIX!' before final history lands (B-5)"
        );
        assert!(visible_ids(&post_core).contains(&"m-next".to_string()));
        // Final replaced history ("FIX!") arrives: retires cleanly and keeps "FIX!".
        let mut post_final = page(0, 2, 2);
        post_final.items[1] = Item::new(
            "m-post".into(),
            Role::Assistant,
            vec![Block::Text("FIX!".into())],
        );
        post_final.positions.insert("m-post".into(), (1, 0));
        post_core.present_history(&post_key, &Arc::new(post_final));
        assert_eq!(
            post_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-post")
                .unwrap()
                .text(),
            "FIX!"
        );
        post_core.read_live(&post_key, |live| {
            assert!(
                !live.streamed.iter().any(|s| s.id == "m-post"),
                "matching final history must retire m-post cleanly"
            );
        });

        // B-5 Round 7 counterexample A: shortened prefix (`first` rev=1 -> `fir` rev=2)
        // must NOT revert to stale checkpoint `first` (rev=1, final=false) after unbind!
        let r7_pref_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r7_pref_key = ConversationKey::new("host", "r7-shorten-prefix");
        select(&r7_pref_core, &r7_pref_key);
        let mut stale_first = Item::new(
            "m-r7p".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        stale_first.stream_revision = Some(1);
        stale_first.stream_final = Some(false);
        let mut r7_pref_page = page(0, 2, 2);
        r7_pref_page.items[1] = stale_first;
        r7_pref_page.positions.insert("m-r7p".into(), (1, 0));
        r7_pref_core.present_history(&r7_pref_key, &Arc::new(r7_pref_page.clone()));
        let mut r7_pref_rt = RuntimeState::default();
        r7_pref_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r7p", "turn": { "id": "turn-r7p" } }
            }),
            "t-r7p",
        );
        r7_pref_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-r7p", "item": { "id": "m-r7p", "type": "agentMessage", "text": "fir", "replace": true, "streamRevision": 2, "streamFinal": false } }
            }),
            "t-r7p",
        );
        r7_pref_core.update_live(&r7_pref_key, |live| {
            live.route(&r7_pref_rt);
            live.bind(None, false);
        });
        r7_pref_core.present_history(&r7_pref_key, &Arc::new(r7_pref_page));
        assert_eq!(
            r7_pref_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r7p")
                .unwrap()
                .text(),
            "fir",
            "versioned shortened prefix 'fir' (rev=2) must NOT revert to stale 'first' (rev=1) (B-5)"
        );

        // B-5 Round 7 counterexample B: disconnect rewrite (`FIX!` rev=3, final=false)
        // must yield to final persisted `FINAL reply` (rev=4, final=true)!
        let r7_fin_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r7_fin_key = ConversationKey::new("host", "r7-disconnect-final");
        select(&r7_fin_core, &r7_fin_key);
        let mut r7_fin_stale = Item::new(
            "m-r7f".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        r7_fin_stale.stream_revision = Some(1);
        r7_fin_stale.stream_final = Some(false);
        let mut r7_fin_p1 = page(0, 2, 2);
        r7_fin_p1.items[1] = r7_fin_stale;
        r7_fin_p1.positions.insert("m-r7f".into(), (1, 0));
        r7_fin_core.present_history(&r7_fin_key, &Arc::new(r7_fin_p1));
        let mut r7_fin_rt = RuntimeState::default();
        r7_fin_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r7f", "turn": { "id": "turn-r7f" } }
            }),
            "t-r7f",
        );
        r7_fin_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-r7f", "item": { "id": "m-r7f", "type": "agentMessage", "text": "FIX!", "replace": true, "streamRevision": 3, "streamFinal": false } }
            }),
            "t-r7f",
        );
        r7_fin_core.update_live(&r7_fin_key, |live| {
            live.route(&r7_fin_rt);
            live.bind(None, false);
        });
        let mut final_item = Item::new(
            "m-r7f".into(),
            Role::Assistant,
            vec![Block::Text("FINAL reply".into())],
        );
        final_item.stream_revision = Some(4);
        final_item.stream_final = Some(true);
        let mut r7_fin_p2 = page(0, 2, 2);
        r7_fin_p2.items[1] = final_item;
        r7_fin_p2.positions.insert("m-r7f".into(), (1, 0));
        r7_fin_core.present_history(&r7_fin_key, &Arc::new(r7_fin_p2));
        assert_eq!(
            r7_fin_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r7f")
                .unwrap()
                .text(),
            "FINAL reply",
            "final persisted 'FINAL reply' (final=true, rev=4) must supersede 'FIX!' (final=false, rev=3) (B-5)"
        );
        r7_fin_core.read_live(&r7_fin_key, |live| {
            assert!(!live.streamed.iter().any(|s| s.id == "m-r7f"));
        });

        // B-8 Round 7 counterexamples A & B:
        // (A) equal-length stale checkpoint (524,288 'b', rev=1, final=false) vs replaced 524,288 'a'
        //     grown by +1 B (rev=3, final=false, capped=true) must NOT roll back to 'b'!
        // (B) shorter final record ("FINAL", rev=4, final=true) after frozen 524,288 'a' capped
        //     prefix MUST immediately take over and retire the live prefix!
        let r7_cap_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r7_cap_key = ConversationKey::new("host", "r7-equal-len-and-short-final");
        select(&r7_cap_core, &r7_cap_key);
        let mut stale_b = Item::new(
            "m-r7c".into(),
            Role::Assistant,
            vec![Block::Text("b".repeat(cap_len))],
        );
        stale_b.stream_revision = Some(1);
        stale_b.stream_final = Some(false);
        let mut r7_cap_p1 = page(0, 2, 2);
        r7_cap_p1.items[1] = stale_b;
        r7_cap_p1.positions.insert("m-r7c".into(), (1, 0));
        r7_cap_core.present_history(&r7_cap_key, &Arc::new(r7_cap_p1));
        let mut r7_cap_rt = RuntimeState::default();
        r7_cap_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r7c", "turn": { "id": "turn-r7c" } }
            }),
            "t-r7c",
        );
        r7_cap_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-r7c", "item": { "id": "m-r7c", "type": "agentMessage", "text": "a".repeat(cap_len), "replace": true, "streamRevision": 2, "streamFinal": false } }
            }),
            "t-r7c",
        );
        r7_cap_core.update_live(&r7_cap_key, |live| live.route(&r7_cap_rt));
        assert!(
            r7_cap_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r7c")
                .unwrap()
                .text()
                .starts_with("aa")
        );
        // +1 byte triggers `capped = true`, freezing `streamRevision` at 2 (the last stored text).
        r7_cap_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-r7c", "itemId": "m-r7c", "streamRevision": 3, "delta": "a" }
            }),
            "t-r7c",
        );
        r7_cap_core.update_live(&r7_cap_key, |live| {
            live.route(&r7_cap_rt);
            live.bind(None, false);
        });
        let eq_snap = r7_cap_core
            .snapshot()
            .conversation
            .iter()
            .find(|m| m.id == "m-r7c")
            .unwrap()
            .text();
        assert_eq!(eq_snap.len(), cap_len);
        assert!(
            eq_snap.starts_with("aa"),
            "capped 524,288 'a' (rev=3) must NOT revert to equal-length stale 524,288 'b' (rev=1) (B-8)"
        );
        // Shorter final persisted record ("FINAL", rev=4, final=true) supersedes frozen capped prefix.
        let mut short_final = Item::new(
            "m-r7c".into(),
            Role::Assistant,
            vec![Block::Text("FINAL".into())],
        );
        short_final.stream_revision = Some(4);
        short_final.stream_final = Some(true);
        let mut r7_cap_p2 = page(0, 2, 2);
        r7_cap_p2.items[1] = short_final;
        r7_cap_p2.positions.insert("m-r7c".into(), (1, 0));
        r7_cap_core.present_history(&r7_cap_key, &Arc::new(r7_cap_p2));
        assert_eq!(
            r7_cap_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r7c")
                .unwrap()
                .text(),
            "FINAL",
            "shorter final persisted 'FINAL' (final=true, rev=4) must supersede capped 524,288 'a' (B-8)"
        );
        r7_cap_core.read_live(&r7_cap_key, |live| {
            assert!(!live.streamed.iter().any(|s| s.id == "m-r7c"));
        });

        // B-8 Round 8 repro: 9 chunks of 65,536 'a' (frozen at 524,288 B rev=8) while a 589,824 B
        // rev=9 non-final checkpoint is already loaded. A rev=10 delta (+1 B) AND a truncated
        // rev=10 streamFinal=true completed MUST NOT advance live's revision past 8, so the
        // longer 589,824 B rev=9 checkpoint stays displayed without shrinking back to 524,288 B!
        let r8_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r8_key = ConversationKey::new("host", "r8-capped-rev-freeze");
        select(&r8_core, &r8_key);
        let chunk = 65_536;
        let cp_len = chunk * 9; // 589,824 B
        let mut r8_rt = RuntimeState::default();
        r8_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r8", "turn": { "id": "turn-r8" } }
            }),
            "t-r8",
        );
        for rev in 1..=9u64 {
            r8_rt.ingest(
                &serde_json::json!({
                    "method": "item/agentMessage/delta",
                    "params": { "threadId": "t-r8", "itemId": "m-r8", "streamRevision": rev, "delta": "a".repeat(chunk) }
                }),
                "t-r8",
            );
        }
        let mut cp9 = Item::new(
            "m-r8".into(),
            Role::Assistant,
            vec![Block::Text("a".repeat(cp_len))],
        );
        cp9.stream_revision = Some(9);
        cp9.stream_final = Some(false);
        let mut r8_page = page(0, 2, 2);
        r8_page.items[1] = cp9;
        r8_page.positions.insert("m-r8".into(), (1, 0));
        r8_core.present_history(&r8_key, &Arc::new(r8_page));
        r8_core.update_live(&r8_key, |live| live.route(&r8_rt));
        assert_eq!(
            r8_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r8")
                .unwrap()
                .text()
                .len(),
            cp_len
        );
        // Rev 10 delta (+1 B) and rev 10 truncated completed must keep all 589,824 B visible!
        r8_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-r8", "itemId": "m-r8", "streamRevision": 10, "delta": "a" }
            }),
            "t-r8",
        );
        r8_core.update_live(&r8_key, |live| live.route(&r8_rt));
        assert_eq!(
            r8_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r8")
                .unwrap()
                .text()
                .len(),
            cp_len,
            "post-cap rev=10 delta must NOT shrink 589,824 B rev=9 checkpoint back to 524,288 B (B-8)"
        );
        r8_rt.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t-r8", "item": { "id": "m-r8", "type": "agentMessage", "text": "a".repeat(chunk), "truncated": true, "streamRevision": 10, "streamFinal": true } }
            }),
            "t-r8",
        );
        r8_core.update_live(&r8_key, |live| live.route(&r8_rt));
        assert_eq!(
            r8_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r8")
                .unwrap()
                .text()
                .len(),
            cp_len,
            "truncated rev=10 completed must NOT shrink 589,824 B rev=9 checkpoint (B-8)"
        );

        // B-8 Round 9 repro: 9 x 60,000 'a' (frozen at 480,000 B rev=8) -> truncated rev=10
        // completed expands live preview to 524,288 B (still rev=8, final=false, capped=true)
        // -> late 480,000 B rev=8 non-final checkpoint arrives and MUST keep 524,288 B visible
        // -> final record (540,000 B, rev=10, final=true) retires live cleanly.
        let r9_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r9_key = ConversationKey::new("host", "r9-late-cp-after-expanded-preview");
        select(&r9_core, &r9_key);
        r9_core.present_history(&r9_key, &Arc::new(page(0, 1, 1)));
        let mut r9_rt = RuntimeState::default();
        r9_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r9", "turn": { "id": "turn-r9" } }
            }),
            "t-r9",
        );
        for rev in 1..=9u64 {
            r9_rt.ingest(
                &serde_json::json!({
                    "method": "item/agentMessage/delta",
                    "params": { "threadId": "t-r9", "itemId": "m-r9", "streamRevision": rev, "delta": "a".repeat(60_000) }
                }),
                "t-r9",
            );
        }
        r9_rt.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t-r9", "item": { "id": "m-r9", "type": "agentMessage", "text": "a".repeat(cap_len), "truncated": true, "streamRevision": 10, "streamFinal": true } }
            }),
            "t-r9",
        );
        r9_core.update_live(&r9_key, |live| {
            live.route(&r9_rt);
            live.bind(None, false);
        });
        assert_eq!(
            r9_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r9")
                .unwrap()
                .text()
                .len(),
            cap_len
        );
        let mut r9_late_cp = Item::new(
            "m-r9".into(),
            Role::Assistant,
            vec![Block::Text("a".repeat(480_000))],
        );
        r9_late_cp.stream_revision = Some(8);
        r9_late_cp.stream_final = Some(false);
        let mut r9_page1 = page(0, 2, 2);
        r9_page1.items[1] = r9_late_cp;
        r9_page1.positions.insert("m-r9".into(), (1, 0));
        r9_core.present_history(&r9_key, &Arc::new(r9_page1));
        assert_eq!(
            r9_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r9")
                .unwrap()
                .text()
                .len(),
            cap_len,
            "late 480,000 B rev=8 checkpoint must NOT shrink 524,288 B expanded preview (B-8)"
        );
        r9_core.read_live(&r9_key, |live| {
            assert!(
                live.streamed.iter().any(|s| s.id == "m-r9"),
                "late shorter rev=8 checkpoint must NOT retire expanded 524,288 B preview"
            );
        });
        let mut r9_final = Item::new(
            "m-r9".into(),
            Role::Assistant,
            vec![Block::Text("a".repeat(540_000))],
        );
        r9_final.stream_revision = Some(10);
        r9_final.stream_final = Some(true);
        let mut r9_page2 = page(0, 2, 2);
        r9_page2.items[1] = r9_final;
        r9_page2.positions.insert("m-r9".into(), (1, 0));
        r9_core.present_history(&r9_key, &Arc::new(r9_page2));
        assert_eq!(
            r9_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-r9")
                .unwrap()
                .text()
                .len(),
            540_000
        );
        r9_core.read_live(&r9_key, |live| {
            assert!(
                !live.streamed.iter().any(|s| s.id == "m-r9"),
                "final rev=10 record must retire m-r9 cleanly"
            );
        });

        // B-8 Round 10 repro: same arrival order as Round 9, except the late rev=8 checkpoint
        // projected the Markdown image link into a 2-block `[Attachment, Text]` item. Even with
        // `active == false`, the unconfirmed 524,288 B capped preview MUST merge its trailing
        // 44,288 'b's onto the trailing Text block without duplicating the attachment, and the
        // subsequent final rev=10 record must replace cleanly and retire live once.
        let r10_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r10_key = ConversationKey::new("host", "r10-late-attachment-cp-after-expanded-preview");
        select(&r10_core, &r10_key);
        r10_core.present_history(&r10_key, &Arc::new(page(0, 1, 1)));
        let img_md = "![p](https://example.org/p.png)";
        let body_a = format!("{}END", "a".repeat(480_000 - img_md.len() - 3));
        let prefix_480k = format!("{img_md}{body_a}");
        assert_eq!(prefix_480k.len(), 480_000);
        let mut r10_rt = RuntimeState::default();
        r10_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r10", "turn": { "id": "turn-r10" } }
            }),
            "t-r10",
        );
        for rev in 1..=8u64 {
            let chunk = &prefix_480k[((rev as usize - 1) * 60_000)..(rev as usize * 60_000)];
            r10_rt.ingest(
                &serde_json::json!({
                    "method": "item/agentMessage/delta",
                    "params": { "threadId": "t-r10", "itemId": "m-r10", "streamRevision": rev, "delta": chunk }
                }),
                "t-r10",
            );
        }
        r10_rt.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t-r10", "itemId": "m-r10", "streamRevision": 9, "delta": "b".repeat(60_000) }
            }),
            "t-r10",
        );
        let preview_524k = format!("{prefix_480k}{}", "b".repeat(cap_len - 480_000));
        assert_eq!(preview_524k.len(), cap_len);
        r10_rt.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t-r10", "item": { "id": "m-r10", "type": "agentMessage", "text": preview_524k, "truncated": true, "streamRevision": 10, "streamFinal": true } }
            }),
            "t-r10",
        );
        r10_core.update_live(&r10_key, |live| {
            live.route(&r10_rt);
            live.bind(None, false);
        });
        let img_attachment = Block::Attachment(kite_agent::composer::Attachment {
            id: "att-p".into(),
            name: "p.png".into(),
            mime: "image/png".into(),
            size: 10,
            path: "/tmp/p.png".into(),
        });
        let mut r10_late_cp = Item::new(
            "m-r10".into(),
            Role::Assistant,
            vec![img_attachment.clone(), Block::Text(body_a.clone())],
        );
        r10_late_cp.stream_revision = Some(8);
        r10_late_cp.stream_final = Some(false);
        r10_late_cp.stream_raw_bytes = Some(prefix_480k.len());
        r10_late_cp.stream_raw_sha256 = Some(kite_agent::fingerprint(&prefix_480k));
        let mut r10_page1 = page(0, 2, 2);
        r10_page1.items[1] = r10_late_cp;
        r10_page1.positions.insert("m-r10".into(), (1, 0));
        r10_core.present_history(&r10_key, &Arc::new(r10_page1));
        let r10_snap1 = r10_core.snapshot();
        let r10_item1 = r10_snap1
            .conversation
            .iter()
            .find(|m| m.id == "m-r10")
            .unwrap();
        let b_count1 = r10_item1.text().bytes().filter(|&c| c == b'b').count();
        assert_eq!(
            b_count1,
            cap_len - 480_000,
            "late 2-block attachment checkpoint must preserve all 44,288 trailing 'b's (B-8)"
        );
        assert_eq!(
            r10_item1.attachments().count(),
            1,
            "attachment must not be duplicated"
        );
        assert!(matches!(
            r10_item1.blocks.first(),
            Some(Block::Attachment(_))
        ));
        r10_core.read_live(&r10_key, |live| {
            assert!(
                live.streamed.iter().any(|s| s.id == "m-r10"),
                "late 2-block rev=8 checkpoint must NOT retire unconfirmed preview"
            );
        });
        let final_body = format!("{body_a}{}", "b".repeat(60_000));
        let mut r10_final = Item::new(
            "m-r10".into(),
            Role::Assistant,
            vec![img_attachment, Block::Text(final_body)],
        );
        r10_final.stream_revision = Some(10);
        r10_final.stream_final = Some(true);
        let mut r10_page2 = page(0, 2, 2);
        r10_page2.items[1] = r10_final;
        r10_page2.positions.insert("m-r10".into(), (1, 0));
        r10_core.present_history(&r10_key, &Arc::new(r10_page2));
        let r10_snap2 = r10_core.snapshot();
        let r10_item2 = r10_snap2
            .conversation
            .iter()
            .find(|m| m.id == "m-r10")
            .unwrap();
        assert_eq!(
            r10_item2.text().bytes().filter(|&c| c == b'b').count(),
            60_000
        );
        assert_eq!(r10_item2.attachments().count(), 1);
        r10_core.read_live(&r10_key, |live| {
            assert!(
                !live.streamed.iter().any(|s| s.id == "m-r10"),
                "final rev=10 record must retire m-r10 once"
            );
        });

        // B-8 Round 11 repros (all 3 boundary cases + rewrite fallback) verified with exact
        // `(stream_raw_bytes, stream_raw_sha256)` — zero `rfind`/`strip_prefix` heuristics!
        let run_r11_case = |label: &str,
                            prefix_480k: String,
                            delta9: String,
                            cp_blocks: Vec<Block>,
                            expect_b: usize,
                            expect_end_count: usize,
                            expect_block_order_trailing_att: bool| {
            let c = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
            let k = ConversationKey::new("host", label);
            select(&c, &k);
            c.present_history(&k, &Arc::new(page(0, 1, 1)));
            assert_eq!(prefix_480k.len(), 480_000);
            let mut r = RuntimeState::default();
            r.ingest(
                &serde_json::json!({
                    "method": "turn/started",
                    "params": { "threadId": label, "turn": { "id": "turn-r11" } }
                }),
                label,
            );
            for rev in 1..=8u64 {
                let chunk = &prefix_480k[((rev as usize - 1) * 60_000)..(rev as usize * 60_000)];
                r.ingest(
                    &serde_json::json!({
                        "method": "item/agentMessage/delta",
                        "params": { "threadId": label, "itemId": "m-r11", "streamRevision": rev, "delta": chunk }
                    }),
                    label,
                );
            }
            r.ingest(
                &serde_json::json!({
                    "method": "item/agentMessage/delta",
                    "params": { "threadId": label, "itemId": "m-r11", "streamRevision": 9, "delta": delta9 }
                }),
                label,
            );
            let preview = format!("{prefix_480k}{delta9}")[..cap_len].to_owned();
            assert_eq!(preview.len(), cap_len);
            r.ingest(
                &serde_json::json!({
                    "method": "item/completed",
                    "params": { "threadId": label, "item": { "id": "m-r11", "type": "agentMessage", "text": preview, "truncated": true, "streamRevision": 10, "streamFinal": true } }
                }),
                label,
            );
            c.update_live(&k, |live| {
                live.route(&r);
                live.bind(None, false);
            });
            let mut cp = Item::new("m-r11".into(), Role::Assistant, cp_blocks);
            cp.stream_revision = Some(8);
            cp.stream_final = Some(false);
            cp.stream_raw_bytes = Some(prefix_480k.len());
            cp.stream_raw_sha256 = Some(kite_agent::fingerprint(&prefix_480k));
            let mut p1 = page(0, 2, 2);
            p1.items[1] = cp;
            p1.positions.insert("m-r11".into(), (1, 0));
            c.present_history(&k, &Arc::new(p1));
            let snap = c.snapshot();
            let item = snap.conversation.iter().find(|m| m.id == "m-r11").unwrap();
            let txt = item.text();
            assert_eq!(
                txt.bytes().filter(|&x| x == b'b').count(),
                expect_b,
                "{label}: must keep all trailing 'b's"
            );
            assert_eq!(
                txt.matches("END").count(),
                expect_end_count,
                "{label}: END occurrence count mismatch"
            );
            assert!(
                !txt.contains(img_md),
                "{label}: must never duplicate raw markdown image string"
            );
            assert_eq!(
                item.attachments().count(),
                1,
                "{label}: must keep exactly 1 attachment"
            );
            if expect_block_order_trailing_att {
                assert!(matches!(item.blocks.get(1), Some(Block::Attachment(_))));
                assert!(matches!(item.blocks.get(2), Some(Block::Text(_))));
            }
            c.read_live(&k, |live| {
                assert!(live.streamed.iter().any(|s| s.id == "m-r11"));
            });
            let mut fin = Item::new(
                "m-r11".into(),
                Role::Assistant,
                vec![Block::Text("FINAL".into())],
            );
            fin.stream_revision = Some(10);
            fin.stream_final = Some(true);
            let mut p2 = page(0, 2, 2);
            p2.items[1] = fin;
            p2.positions.insert("m-r11".into(), (1, 0));
            c.present_history(&k, &Arc::new(p2));
            c.read_live(&k, |live| {
                assert!(!live.streamed.iter().any(|s| s.id == "m-r11"));
            });
        };
        let att_r11 = Block::Attachment(kite_agent::composer::Attachment {
            id: "att-r11".into(),
            name: "p.png".into(),
            mime: "image/png".into(),
            size: 10,
            path: "/tmp/p.png".into(),
        });
        // 1. Repeated `END` token: 479,966 'a' + img + END, then 44,285 'b' + END + 15,712 'c'
        let a_479966 = "a".repeat(480_000 - img_md.len() - 3);
        run_r11_case(
            "r11-repeated-end",
            format!("{a_479966}{img_md}END"),
            format!("{}END{}", "b".repeat(44_285), "c".repeat(15_712)),
            vec![
                Block::Text(a_479966.clone()),
                att_r11.clone(),
                Block::Text("END".into()),
            ],
            44_285,
            2,
            false,
        );
        // 2. Trailing image at end of checkpoint: 479,966 'a' + END + img, then 60,000 'b'
        run_r11_case(
            "r11-trailing-image",
            format!("{a_479966}END{img_md}"),
            "b".repeat(60_000),
            vec![Block::Text(format!("{a_479966}END")), att_r11.clone()],
            44_288,
            1,
            true,
        );
        // 3. Leading image + repeated 'a' body: img + 479,969 'a', then 60,000 'b'
        let a_479969 = "a".repeat(480_000 - img_md.len());
        run_r11_case(
            "r11-leading-image-all-a",
            format!("{img_md}{a_479969}"),
            "b".repeat(60_000),
            vec![att_r11.clone(), Block::Text(a_479969)],
            44_288,
            0,
            false,
        );
        // 4. Rewritten prefix (hash mismatch): replaces cleanly with newer live text (no stale "first").
        let rw_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let rw_key = ConversationKey::new("host", "r11-rewritten-prefix");
        select(&rw_core, &rw_key);
        let mut rw_cp = Item::new(
            "m-rw".into(),
            Role::Assistant,
            vec![Block::Text("first ".into()), att_r11],
        );
        rw_cp.stream_revision = Some(1);
        rw_cp.stream_final = Some(false);
        rw_cp.stream_raw_bytes = Some(format!("first {img_md}").len());
        rw_cp.stream_raw_sha256 = Some(kite_agent::fingerprint(&format!("first {img_md}")));
        let mut rw_p1 = page(0, 2, 2);
        rw_p1.items[1] = rw_cp;
        rw_p1.positions.insert("m-rw".into(), (1, 0));
        rw_core.present_history(&rw_key, &Arc::new(rw_p1));
        let mut rw_rt = RuntimeState::default();
        rw_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-rw", "turn": { "id": "turn-rw" } }
            }),
            "t-rw",
        );
        rw_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-rw", "item": { "id": "m-rw", "type": "agentMessage", "text": "REWRITTEN tail", "replace": true, "streamRevision": 2, "streamFinal": false } }
            }),
            "t-rw",
        );
        rw_core.update_live(&rw_key, |live| live.route(&rw_rt));
        assert_eq!(
            rw_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-rw")
                .unwrap()
                .text(),
            "REWRITTEN tail"
        );

        // B-8 Round 14 repro A: final live completion frame (33 B raw Markdown, rev=2, final=true)
        // arrives before the finalized 2-attachment persisted record (`[Text("A"), Att1, Text("B"), Att2]`,
        // rev=2, final=true, projected text = 2 B). Persisted MUST win, keeping BOTH attachments in
        // exact order, and retire the live copy cleanly once!
        let r14_att1 = Block::Attachment(kite_agent::composer::Attachment {
            id: "att-md".into(),
            name: "p.png".into(),
            mime: "image/png".into(),
            size: 10,
            path: "/tmp/p.png".into(),
        });
        let r14_att2 = Block::Attachment(kite_agent::composer::Attachment {
            id: "att-native".into(),
            name: "n.png".into(),
            mime: "image/png".into(),
            size: 12,
            path: "/tmp/n.png".into(),
        });
        let r14_raw = "A![x](https://example.com/p.png)B";
        assert_eq!(r14_raw.len(), 33);
        let r14_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r14_key = ConversationKey::new("host", "r14-final-tie-attachments");
        select(&r14_core, &r14_key);
        r14_core.present_history(&r14_key, &Arc::new(page(0, 1, 1)));
        let mut r14_rt = RuntimeState::default();
        r14_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r14", "turn": { "id": "turn-r14" } }
            }),
            "t-r14",
        );
        r14_rt.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t-r14", "item": { "id": "m-r14", "type": "agentMessage", "text": r14_raw, "streamRevision": 2, "streamFinal": true } }
            }),
            "t-r14",
        );
        r14_core.update_live(&r14_key, |live| {
            live.route(&r14_rt);
            live.bind(None, false);
        });
        let mut r14_final = Item::new(
            "m-r14".into(),
            Role::Assistant,
            vec![
                Block::Text("A".into()),
                r14_att1.clone(),
                Block::Text("B".into()),
                r14_att2.clone(),
            ],
        );
        r14_final.stream_revision = Some(2);
        r14_final.stream_final = Some(true);
        let mut r14_page = page(0, 2, 2);
        r14_page.items[1] = r14_final;
        r14_page.positions.insert("m-r14".into(), (1, 0));
        r14_core.present_history(&r14_key, &Arc::new(r14_page));
        let r14_snap = r14_core.snapshot();
        let r14_item = r14_snap
            .conversation
            .iter()
            .find(|m| m.id == "m-r14")
            .unwrap();
        assert_eq!(
            r14_item.blocks,
            vec![
                Block::Text("A".into()),
                r14_att1.clone(),
                Block::Text("B".into()),
                r14_att2.clone(),
            ],
            "equal (final=true, rev=2) persisted record must preserve both attachments in order (B-8)"
        );
        r14_core.read_live(&r14_key, |live| {
            assert!(
                !live.streamed.iter().any(|s| s.id == "m-r14"),
                "final rev=2 persisted record must retire live completion frame once"
            );
        });

        // B-8 Round 14 repro B: non-final projected attachment checkpoint tie (rev=2, final=false,
        // projected text = 2 B, raw_bytes = 33) vs 33 B live frame (rev=2, final=false) preserves
        // both attachments cleanly without wiping them.
        let r14b_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let r14b_key = ConversationKey::new("host", "r14-nonfinal-tie-raw-bytes");
        select(&r14b_core, &r14b_key);
        r14b_core.present_history(&r14b_key, &Arc::new(page(0, 1, 1)));
        let mut r14b_rt = RuntimeState::default();
        r14b_rt.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t-r14b", "turn": { "id": "turn-r14b" } }
            }),
            "t-r14b",
        );
        r14b_rt.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t-r14b", "item": { "id": "m-r14b", "type": "agentMessage", "text": r14_raw, "streamRevision": 2, "streamFinal": false } }
            }),
            "t-r14b",
        );
        r14b_core.update_live(&r14b_key, |live| live.route(&r14b_rt));
        let mut r14b_cp = Item::new(
            "m-r14b".into(),
            Role::Assistant,
            vec![
                Block::Text("A".into()),
                r14_att1.clone(),
                Block::Text("B".into()),
                r14_att2.clone(),
            ],
        );
        r14b_cp.stream_revision = Some(2);
        r14b_cp.stream_final = Some(false);
        r14b_cp.stream_raw_bytes = Some(33);
        r14b_cp.stream_raw_sha256 = Some(kite_agent::fingerprint(r14_raw));
        let mut r14b_page = page(0, 2, 2);
        r14b_page.items[1] = r14b_cp;
        r14b_page.positions.insert("m-r14b".into(), (1, 0));
        r14b_core.present_history(&r14b_key, &Arc::new(r14b_page));
        let r14b_snap = r14b_core.snapshot();
        let r14b_item = r14b_snap
            .conversation
            .iter()
            .find(|m| m.id == "m-r14b")
            .unwrap();
        assert_eq!(
            r14b_item.blocks,
            vec![
                Block::Text("A".into()),
                r14_att1,
                Block::Text("B".into()),
                r14_att2,
            ],
            "equal (final=false, rev=2) projected checkpoint with raw_bytes=33 must preserve both attachments (B-8)"
        );

        // B-8 Round 5 repro: reconnect with fresh RuntimeState emitting `item/started { replace: true }`
        // replaces the stale persisted checkpoint "first" -> "FIX".
        let rec_core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let rec_key = ConversationKey::new("host", "r5-resume-replace");
        select(&rec_core, &rec_key);
        let mut rec_page = page(0, 2, 2);
        rec_page.items[1] = Item::new(
            "m-res".into(),
            Role::Assistant,
            vec![Block::Text("first".into())],
        );
        rec_page.positions.insert("m-res".into(), (1, 0));
        rec_core.present_history(&rec_key, &Arc::new(rec_page));
        rec_core.update_live(&rec_key, |live| {
            live.bind(None, false);
            let mut resumed_rt = RuntimeState::default();
            resumed_rt.ingest(
                &serde_json::json!({
                    "method": "item/started",
                    "params": { "threadId": "t-res", "item": { "id": "m-res", "type": "agentMessage", "text": "FIX", "replace": true } }
                }),
                "t-res",
            );
            live.merge_runtime_stream(&resumed_rt);
        });
        assert_eq!(
            rec_core
                .snapshot()
                .conversation
                .iter()
                .find(|m| m.id == "m-res")
                .unwrap()
                .text(),
            "FIX",
            "thread/resume item/started with replace=true must update stale checkpoint (B-8)"
        );
    }

    #[test]
    fn interior_gap_exceeding_32_pages_sets_failed_divider() {
        let core = AppCore::new(Arc::new(Secrets), Arc::new(Silent));
        let key = ConversationKey::new("host", "chat");
        select(&core, &key);
        core.present_history(&key, &Arc::new(page(0, 1, 35)));
        core.present_history(&key, &Arc::new(page(34, 35, 35)));
        let scope = key.history_scope(None);
        let token = core
            .read_live(&key, |live| live.transcript.generation)
            .unwrap();

        // Drain 32 consecutive single-offset After pages; gap [33..34) still remains!
        for step in 1usize..=32 {
            core.update_live(&key, |live| {
                let req = live.transcript.next().unwrap();
                assert!(req.newer());
                assert_eq!(
                    live.ingest_page(&scope, token, &req, &page(step, step + 1, 35)),
                    Some(true)
                );
            });
        }
        let still_gapped = core
            .read_live(&key, |live| live.transcript.has_interior_gap())
            .unwrap();
        assert!(still_gapped);
        // Applying the same cap transition used by `sync_history` exposes `interior_gap_failed`.
        core.update_live(&key, |live| {
            live.transcript.syncing = false;
            live.transcript.failed = true;
            live.transcript.problem = "interior gap exceeded auto-drain limit".into();
            live.history_status = live.transcript.status();
        });
        let status = core.snapshot().history_status;
        assert!(status.has_interior_gap);
        assert!(status.interior_gap_failed);
        assert!(status.interior_gap_index.is_some());
    }
}
