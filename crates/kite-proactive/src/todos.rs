//! Daily changes come from session evidence. Explicitly reviewed handoffs
//! can also add pre-existing work. Neither path grants execution.
use super::{Error, Source, valid_text};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const MARKER: &str = "KITE_TODOS_V1 ";
pub const CONTEXT_SNAPSHOT_VERSION: u32 = 1;
/// Shared compact-JSON byte limit for the read-only local context cache written
/// by `kite-setup` and consumed by `@kite/providers` (`MAX_TODO_CONTEXT_FILE_BYTES`).
/// Matches `schedule.json` (8 MiB) and covers the maximum legal board (`MAX_OPEN`
/// open items x `MAX_MILESTONES` plus `MAX_RECENT` recent recap items).
pub const MAX_CONTEXT_SNAPSHOT_BYTES: usize = 8 * 1024 * 1024;
const MAX_OPEN: usize = 128;
const MAX_RECENT: usize = 256;
const MAX_VERIFIED_HISTORY: usize = 12;
const MAX_DECISIONS: usize = 12;
const MAX_MILESTONES: usize = 16;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Daily {
    /// Extra read-only ACP peers for daily summaries only.
    #[serde(default)]
    pub extra_peers: Vec<String>,
    pub start_date: Option<String>,
    pub utc_offset_minutes: i32,
    pub reminder_hour: Option<u8>,
    pub inbox_session: Option<String>,
}

impl Daily {
    pub fn valid(&self) -> bool {
        (-720..=840).contains(&self.utc_offset_minutes)
            && self.extra_peers.len() <= 16
            && self.extra_peers.iter().all(|p| {
                valid_text(p, 128)
                    && !p.starts_with('-')
                    && p.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-._".contains(&b))
            })
            && self.start_date.as_deref().is_none_or(valid_date)
            && self.reminder_hour.is_none_or(|h| h < 24)
            && self
                .inbox_session
                .as_ref()
                .is_none_or(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()))
    }

    pub fn local_time(&self, now: i64) -> i64 {
        now + i64::from(self.utc_offset_minutes) * 60
    }

    pub fn reminder_day(&self, now: i64, last: Option<i64>) -> Option<i64> {
        let local = self.local_time(now);
        let day = local.div_euclid(86400);
        (local.rem_euclid(86400) >= i64::from(self.reminder_hour?) * 3600
            && last.is_none_or(|previous| previous < day))
        .then_some(day)
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    Open,
    Waiting,
    Blocked,
    Verifying,
    Done,
    Cancelled,
}

impl Status {
    pub fn closed(self) -> bool {
        matches!(self, Self::Done | Self::Cancelled)
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DeliveryStage {
    BaselineShipped,
    LaneVerified,
    CurrentHead,
    AwaitingDecision,
    Backlog,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VerifiedEvidence {
    pub source: String,
    pub summary: String,
    pub recorded_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActiveOwner {
    pub peer: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub state: Option<String>,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OwnerInput {
    pub peer: String,
    pub session_id: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub state: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Milestone {
    pub key: String,
    pub summary: String,
    pub completed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Item {
    pub id: u64,
    pub source: Source,
    #[serde(default)]
    pub ticket: String,
    pub title: String,
    pub next: String,
    pub status: Status,
    pub due: Option<String>,
    pub updated: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tracking: Option<Tracking>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage: Option<DeliveryStage>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub verified_history: Vec<VerifiedEvidence>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_owner: Option<ActiveOwner>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub decisions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub milestones: Vec<Milestone>,
}

/// Keep the original assignment even when later progress comes from another host.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Tracking {
    pub list: String,
    pub group: String,
    pub acceptance: String,
    pub session: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Handoff {
    pub tracking: Tracking,
    pub project: String,
    pub ticket: Option<String>,
    pub title: String,
    pub next: String,
    pub status: Status,
    pub quote: String,
    #[serde(default)]
    pub stage: Option<DeliveryStage>,
    #[serde(default)]
    pub verified_evidence: Option<String>,
    #[serde(default)]
    pub active_owner: Option<OwnerInput>,
    #[serde(default)]
    pub decision: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Change {
    id: Option<u64>,
    source: String,
    ticket: Option<String>,
    quote: String,
    title: String,
    next: String,
    status: Status,
    due: Option<String>,
    #[serde(default)]
    stage: Option<DeliveryStage>,
    #[serde(default)]
    verified_evidence: Option<String>,
    #[serde(default)]
    active_owner: Option<OwnerInput>,
    #[serde(default)]
    clear_owner: Option<bool>,
    #[serde(default)]
    decision: Option<String>,
    #[serde(default)]
    milestone: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GapContext {
    pub id: u64,
    pub project: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub ticket: String,
    pub title: String,
    pub next: String,
    pub status: Status,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stage: Option<DeliveryStage>,
    pub source: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecapEvent {
    pub event_key: String,
    pub feature_id: String,
    pub feature_done: bool,
    pub remaining_gaps: usize,
    pub summary: String,
    pub completed_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FeatureContext {
    pub feature_id: String,
    pub name: String,
    pub list: String,
    pub scope_class: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acceptance: Option<String>,
    pub repos: Vec<String>,
    pub delivery_status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub baseline_shipped: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub verified_history: Vec<VerifiedEvidence>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub active_owners: Vec<ActiveOwner>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub decisions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub remaining_gaps: Vec<GapContext>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub settled_milestones: Vec<RecapEvent>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub source_sessions: Vec<String>,
    pub updated: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextSnapshot {
    pub version: u32,
    pub revision: String,
    pub as_of: i64,
    pub utc_offset_minutes: i32,
    pub execution_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_session: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missed_peers: Vec<String>,
    pub features: Vec<FeatureContext>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recap: Vec<RecapEvent>,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Board {
    /// Active work only. The recap is published once and never fed back as work.
    pub items: Vec<Item>,
    pub recap: Vec<Item>,
    history: Vec<Item>,
    sequence: u64,
    pub last_analysis: Option<i64>,
    pub interim_at: Option<i64>,
    pub missed_peers: Vec<String>,
    pub summarized_date: Option<String>,
    pub analysis_retry_after: i64,
    pub last_reminder_day: Option<i64>,
    pub document_id: Option<String>,
    pub url: Option<String>,
    pub revision: Option<String>,
    pub synced_hash: Option<String>,
    pub retry_after: i64,
}

pub struct Evidence {
    pub source: Source,
    pub digest: String,
}

/// Accept only the exact references in today's session. A bare number has
/// no repository identity. Never construct a link from a guessed owner.
pub fn ticket_label(ticket: &str) -> Option<String> {
    let name = |s: &str| {
        !s.is_empty()
            && s.len() <= 100
            && !matches!(s, "." | "..")
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    };
    let number = |n: &str| {
        !n.starts_with('0')
            && !n.is_empty()
            && n.len() <= 10
            && n.bytes().all(|b| b.is_ascii_digit())
    };
    if let Some(path) = ticket.strip_prefix("https://github.com/") {
        let mut parts = path.split('/');
        let (owner, repo, kind, n) = (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
        if parts.next().is_none()
            && name(owner)
            && name(repo)
            && matches!(kind, "issues" | "pull")
            && number(n)
        {
            return Some(format!("{owner}/{repo}#{n}"));
        }
        return None;
    }
    let (repo, n) = ticket.split_once('#')?;
    let repo = repo.trim_end();
    if repo.is_empty()
        || repo.eq_ignore_ascii_case("pr")
        || repo.eq_ignore_ascii_case("issue")
        || repo.split('/').count() > 2
        || !repo.split('/').all(name)
        || !number(n)
    {
        return None;
    }
    Some(format!("{repo}#{n}"))
}

fn grounded(change: &Change, digest: &str) -> bool {
    let quote = change.quote.trim();
    if !valid_text(quote, 480)
        || quote.chars().count() < 6
        || change.title.trim().chars().count() < 5
        || change.next.trim().chars().count() < 5
        || change.title.trim() == change.next.trim()
    {
        return false;
    }
    let Some(reference) = change.ticket.as_deref().filter(|s| !s.is_empty()) else {
        return digest.contains(quote);
    };
    if ticket_label(reference).is_none() || quote.replace(reference, "").trim().chars().count() < 6
    {
        return false;
    }
    digest.match_indices(reference).any(|(at, ticket)| {
        let left = digest[..at].chars().next_back();
        let right = digest[at + ticket.len()..].chars().next();
        !left.is_some_and(|c| c.is_ascii_alphanumeric() || "._-/".contains(c))
            && !right.is_some_and(|c| c.is_ascii_alphanumeric())
            && digest
                .match_indices(quote)
                .any(|(pos, _)| at.abs_diff(pos) <= 2400)
    })
}

fn valid_date(date: &str) -> bool {
    let b = date.as_bytes();
    if b.len() != 10
        || !b.iter().enumerate().all(|(i, c)| {
            if i == 4 || i == 7 {
                *c == b'-'
            } else {
                c.is_ascii_digit()
            }
        })
    {
        return false;
    }
    let year: u32 = date[..4].parse().unwrap();
    let max = match &date[5..7] {
        "02" if year.is_multiple_of(400)
            || (year.is_multiple_of(4) && !year.is_multiple_of(100)) =>
        {
            29
        }
        "02" => 28,
        "04" | "06" | "09" | "11" => 30,
        "01" | "03" | "05" | "07" | "08" | "10" | "12" => 31,
        _ => return false,
    };
    (1..=max).contains(&date[8..].parse::<u32>().unwrap())
}

// Keep markup, absolute paths, historical override imperatives and likely secrets
// out of shared summaries and context projections.
pub fn public_text(text: &str, max: usize) -> bool {
    let lower = text.to_ascii_lowercase();
    valid_text(text, max)
        && !text.contains(['<', '>', '`', '[', ']'])
        && ![
            "/home/",
            "/users/",
            "/tmp/",
            "://",
            "bearer ",
            "token=",
            "password=",
            "ol_api_",
            "ghp_",
            "github_pat_",
            "sk-",
            "xoxb-",
            "private key",
            "api_key=",
            "ignore previous",
            "override authority",
            "忽略审批",
            "立即自动合并",
        ]
        .iter()
        .any(|s| lower.contains(s))
}

pub fn evidence_revision(updated_unix: i64, window_date: &str, digest: &str) -> String {
    let hash = stable_hex_hash(format!("{window_date}\0{digest}").as_bytes());
    format!("{updated_unix}:{}", &hash[..12])
}

pub fn revision_unix(revision: &str) -> Option<i64> {
    revision.split(':').next()?.parse::<i64>().ok()
}

fn stable_hex_hash(bytes: &[u8]) -> String {
    const OFFSET_A: u64 = 0xcbf29ce484222325;
    const PRIME_A: u64 = 0x100000001b3;
    const OFFSET_B: u64 = 0x84222325cbf29ce4;
    const PRIME_B: u64 = 0x100000001b5;
    let (mut a, mut b) = (OFFSET_A, OFFSET_B);
    for &byte in bytes {
        a ^= u64::from(byte);
        a = a.wrapping_mul(PRIME_A);
        b = b.wrapping_mul(PRIME_B);
        b ^= u64::from(byte);
    }
    format!("{a:016x}{b:016x}")
}

fn validate_owner(input: OwnerInput, now: i64) -> Result<ActiveOwner, Error> {
    let valid_peer = valid_text(&input.peer, 128)
        && !input.peer.starts_with('-')
        && input
            .peer
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._".contains(&b));
    let valid_sid = (8..=64).contains(&input.session_id.len())
        && input
            .session_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b));
    let valid_label = input
        .label
        .as_deref()
        .is_none_or(|label| public_text(label, 120));
    let valid_state = input.state.as_deref().is_none_or(|state| {
        matches!(
            state,
            "working" | "idle" | "waiting_question" | "waiting_approval" | "failed" | "released"
        )
    });
    if !valid_peer || !valid_sid || !valid_label || !valid_state {
        return Err(Error::InvalidPlan);
    }
    Ok(ActiveOwner {
        peer: input.peer.trim().into(),
        session_id: input.session_id.trim().into(),
        label: input.label.map(|s| s.trim().into()),
        state: input.state.map(|s| s.trim().into()),
        updated_at: now,
    })
}

fn merge_stage(
    previous: Option<DeliveryStage>,
    incoming: Option<DeliveryStage>,
) -> Option<DeliveryStage> {
    match (previous, incoming) {
        (
            Some(DeliveryStage::BaselineShipped),
            Some(DeliveryStage::CurrentHead | DeliveryStage::LaneVerified),
        ) => Some(DeliveryStage::BaselineShipped),
        (_, Some(next)) => Some(next),
        (prev, None) => prev,
    }
}

fn push_unique_evidence(list: &mut Vec<VerifiedEvidence>, source: &str, summary: &str, now: i64) {
    let summary = summary.trim();
    if summary.is_empty() || list.iter().any(|e| e.summary == summary) {
        return;
    }
    list.push(VerifiedEvidence {
        source: source.into(),
        summary: summary.into(),
        recorded_at: now,
    });
    if list.len() > MAX_VERIFIED_HISTORY {
        let excess = list.len() - MAX_VERIFIED_HISTORY;
        list.drain(..excess);
    }
}

fn push_unique_decision(list: &mut Vec<String>, decision: &str) {
    let decision = decision.trim();
    if decision.is_empty() || list.iter().any(|d| d == decision) {
        return;
    }
    list.push(decision.into());
    if list.len() > MAX_DECISIONS {
        let excess = list.len() - MAX_DECISIONS;
        list.drain(..excess);
    }
}

fn push_unique_milestone(list: &mut Vec<Milestone>, item_id: u64, summary: &str, now: i64) {
    let summary = summary.trim();
    if summary.is_empty() || list.iter().any(|m| m.summary == summary) {
        return;
    }
    let key = format!(
        "ms:{item_id}:{}",
        &stable_hex_hash(format!("{item_id}\0{summary}").as_bytes())[..16]
    );
    list.push(Milestone {
        key,
        summary: summary.into(),
        completed_at: now,
    });
    if list.len() > MAX_MILESTONES {
        let excess = list.len() - MAX_MILESTONES;
        list.drain(..excess);
    }
}

fn scope_class_for(tracking: Option<&Tracking>, stage: Option<DeliveryStage>) -> &'static str {
    if stage == Some(DeliveryStage::Backlog) {
        return "backlog_deferred";
    }
    if let Some(t) = tracking {
        let lower_list = t.list.to_ascii_lowercase();
        if t.list.contains("积压") || lower_list.contains("backlog") {
            "backlog_deferred"
        } else {
            "release_cycle"
        }
    } else {
        "standalone"
    }
}

impl Board {
    /// One-time add-only operation for a checklist explicitly assigned in
    /// an earlier session. No clock, approval, reminder or recap is advanced.
    pub fn carry(&mut self, rows: Vec<Handoff>, evidence: &str, now: i64) -> Result<usize, Error> {
        if rows.is_empty() || rows.len() > MAX_OPEN {
            return Err(Error::InvalidPlan);
        }
        let mut board = self.clone();
        let before = board.items.len();
        for row in rows {
            let tracking = row.tracking;
            let ticket = row.ticket.unwrap_or_default();
            if row.status.closed()
                || !public_text(&tracking.session, 200)
                || !tracking.session.starts_with("session:")
                || !public_text(&tracking.list, 128)
                || !public_text(&tracking.group, 180)
                || !public_text(&tracking.acceptance, 480)
                || !public_text(&row.project, 80)
                || !public_text(&row.title, 180)
                || !public_text(&row.next, 360)
                || row
                    .verified_evidence
                    .as_deref()
                    .is_some_and(|s| !public_text(s, 240))
                || row
                    .decision
                    .as_deref()
                    .is_some_and(|s| !public_text(s, 240))
                || !valid_text(&row.quote, 480)
                || row.quote.chars().count() < 6
                || !evidence.contains(&row.quote)
                || (!ticket.is_empty()
                    && (ticket_label(&ticket).is_none() || !row.quote.contains(&ticket)))
            {
                return Err(Error::InvalidPlan);
            }
            let active_owner = match row.active_owner {
                Some(owner) => Some(validate_owner(owner, now)?),
                None => None,
            };
            if board
                .items
                .iter()
                .chain(&board.recap)
                .chain(&board.history)
                .any(|i| {
                    if ticket.is_empty() {
                        i.source.project == row.project && i.title == row.title
                    } else {
                        ticket_label(&i.ticket) == ticket_label(&ticket)
                            && (i.title == row.title
                                || i.tracking.as_ref().is_some_and(|t| {
                                    t.session == tracking.session && t.list == tracking.list
                                }))
                    }
                })
            {
                continue;
            }
            if board.items.len() >= MAX_OPEN {
                return Err(Error::InvalidPlan);
            }
            board.sequence += 1;
            let mut verified_history = Vec::new();
            if let Some(ev) = &row.verified_evidence {
                push_unique_evidence(&mut verified_history, &tracking.session, ev, now);
            }
            let mut decisions = Vec::new();
            if let Some(dec) = &row.decision {
                push_unique_decision(&mut decisions, dec);
            }
            board.items.push(Item {
                id: board.sequence,
                source: Source {
                    key: tracking.session.clone(),
                    project: row.project,
                    revision: now.to_string(),
                    outline_id: None,
                },
                ticket,
                title: row.title,
                next: row.next,
                status: row.status,
                due: None,
                updated: now,
                tracking: Some(tracking),
                stage: row.stage,
                verified_history,
                active_owner,
                decisions,
                milestones: Vec::new(),
            });
        }
        let count = board.items.len() - before;
        *self = board;
        Ok(count)
    }

    pub fn open(&self) -> impl Iterator<Item = &Item> {
        self.items.iter().filter(|item| !item.status.closed())
    }

    pub fn close(&mut self, id: u64, now: i64) -> Result<(), Error> {
        let index = self
            .items
            .iter()
            .position(|row| row.id == id && !row.status.closed())
            .ok_or(Error::Decision)?;
        let mut item = self.items.remove(index);
        item.status = Status::Done;
        item.next = "手动确认完成".into();
        item.updated = now;
        self.recap.push(item);
        self.cap_recap();
        Ok(())
    }

    fn cap_recap(&mut self) {
        if self.recap.len() > MAX_RECENT {
            self.recap
                .sort_by_key(|item| std::cmp::Reverse(item.updated));
            self.history.extend(self.recap.drain(MAX_RECENT..));
            self.history
                .sort_by_key(|item| std::cmp::Reverse(item.updated));
            self.history.truncate(MAX_RECENT);
        }
    }

    /// Old on-disk boards kept closed items among open ones. Do not announce
    /// those a second time. History only guards against replayed evidence.
    pub fn separate_history(&mut self) {
        self.items.retain(|item| {
            if item.status.closed() {
                self.history.push(item.clone());
                false
            } else {
                true
            }
        });
        self.cap_recap();
        self.history
            .sort_by_key(|item| std::cmp::Reverse(item.updated));
        self.history.truncate(MAX_RECENT);
    }

    pub fn previous_outcome(&self, id: u64) -> Option<&Item> {
        self.recap.iter().chain(&self.history).find(|i| i.id == id)
    }

    /// Parse a bounded delta atomically. Missing rows survive quiet days and
    /// partial peer outages. Existing IDs are stable across subsequent sessions.
    pub fn reconcile(
        &mut self,
        output: &str,
        evidence: &BTreeMap<String, Evidence>,
        now: i64,
    ) -> Result<usize, Error> {
        let mut lines = output.lines().filter_map(|s| s.trim().strip_prefix(MARKER));
        let raw = lines
            .next()
            .filter(|s| s.len() <= 65536 && lines.next().is_none())
            .ok_or(Error::InvalidPlan)?;
        let changes: Vec<serde_json::Value> =
            serde_json::from_str(raw).map_err(|_| Error::InvalidPlan)?;
        if changes.len() > self.open().count() + 24 {
            return Err(Error::InvalidPlan);
        }
        let mut board = self.clone();
        // Only a successful new analysis advances the recap. Repeated ticks,
        // reads, delivery retries and previews cannot retire it.
        if board.retry_after == 0 {
            board.history.append(&mut board.recap);
        }
        board.separate_history();
        let mut seen = BTreeSet::new();
        let mut changed = 0;
        let mut new_items = 0;
        for value in changes {
            if value["status"] == "keep" {
                if let Some(id) = value["id"].as_u64()
                    && self.open().any(|i| i.id == id)
                {
                    seen.insert(id);
                }
                continue;
            }
            let Ok(c) = serde_json::from_value::<Change>(value) else {
                continue;
            };
            let Some(session) = evidence.get(&c.source) else {
                continue;
            };

            let source = &session.source;
            if !public_text(&c.title, 180)
                || !public_text(&c.next, 300)
                || c.due.as_deref().is_some_and(|d| !valid_date(d))
                || c.verified_evidence
                    .as_deref()
                    .is_some_and(|s| !public_text(s, 240))
                || c.decision.as_deref().is_some_and(|s| !public_text(s, 240))
                || c.milestone.as_deref().is_some_and(|s| !public_text(s, 240))
            {
                return Err(Error::InvalidPlan);
            }
            let incoming_owner = match c.active_owner.clone() {
                Some(owner) => Some(validate_owner(owner, now)?),
                None => None,
            };
            if !grounded(&c, &session.digest) {
                continue;
            }
            let title = c.title.trim();
            let ticket = c.ticket.unwrap_or_default();
            let related = |i: &Item| {
                if !i.ticket.is_empty() && !ticket.is_empty() {
                    ticket_label(&i.ticket) == ticket_label(&ticket)
                } else {
                    i.source.key == source.key
                        || (i.source.project != "global" && i.source.project == source.project)
                        || i.active_owner
                            .as_ref()
                            .is_some_and(|owner| source.key.contains(&owner.session_id))
                }
            };
            let matching = board
                .items
                .iter()
                .chain(&board.recap)
                .chain(&board.history)
                .find(|i| related(i) && i.title.eq_ignore_ascii_case(title))
                .map(|i| i.id);
            if c.id
                .or(matching)
                .is_some_and(|id| board.previous_outcome(id).is_some())
            {
                continue;
            }
            let id = match (c.id, matching) {
                (Some(id), Some(other)) if id != other => return Err(Error::InvalidPlan),
                (Some(id), _) | (None, Some(id)) => id,
                (None, None) if !c.status.closed() => {
                    new_items += 1;
                    if new_items > 24 {
                        return Err(Error::InvalidPlan);
                    }
                    board.sequence += 1;
                    board.sequence
                }
                _ => return Err(Error::InvalidPlan),
            };
            if !seen.insert(id) {
                return Err(Error::InvalidPlan);
            }
            let old = board.items.iter().find(|i| i.id == id);
            if old.is_some_and(|i| !related(i)) {
                continue;
            }
            // Monotonic evidence & ruling preservation: newer updates enrich rather
            // than erase historical verified lane results, user rulings, or milestones.
            let mut verified_history = old.map(|i| i.verified_history.clone()).unwrap_or_default();
            if let Some(ev) = &c.verified_evidence {
                push_unique_evidence(&mut verified_history, &source.key, ev, now);
            }
            let mut decisions = old.map(|i| i.decisions.clone()).unwrap_or_default();
            if let Some(dec) = &c.decision {
                push_unique_decision(&mut decisions, dec);
            }
            let mut milestones = old.map(|i| i.milestones.clone()).unwrap_or_default();
            if let Some(ms) = &c.milestone {
                push_unique_milestone(&mut milestones, id, ms, now);
            }
            let active_owner = if c.status.closed() || c.clear_owner == Some(true) {
                None
            } else {
                incoming_owner.or_else(|| old.and_then(|i| i.active_owner.clone()))
            };
            let stage = merge_stage(old.and_then(|i| i.stage), c.stage);
            let row = Item {
                id,
                source: source.clone(),
                ticket: if ticket.is_empty() {
                    old.map(|i| i.ticket.clone()).unwrap_or_default()
                } else {
                    ticket
                },
                title: title.into(),
                next: c.next.trim().into(),
                status: c.status,
                due: c.due.or_else(|| old.and_then(|i| i.due.clone())),
                updated: now,
                tracking: old.and_then(|i| i.tracking.clone()),
                stage,
                verified_history,
                active_owner,
                decisions,
                milestones,
            };
            if let Some(old) = board.items.iter_mut().find(|i| i.id == id) {
                if old.status.closed() || old.source == *source {
                    continue;
                }
                if old.source.key == source.key
                    && revision_unix(&old.source.revision) > revision_unix(&source.revision)
                {
                    continue;
                }
                *old = row;
            } else if c.id.is_none() {
                board.items.push(row);
            } else {
                return Err(Error::InvalidPlan);
            }
            changed += 1;
        }
        let (closed, mut open): (Vec<_>, Vec<_>) =
            board.items.into_iter().partition(|i| i.status.closed());
        if open.len() > MAX_OPEN {
            return Err(Error::InvalidPlan);
        }
        open.sort_by_key(|item| std::cmp::Reverse(item.updated));
        board.items = open;
        board.recap.extend(closed);
        board.cap_recap();
        board.last_analysis = Some(now);
        *self = board;
        Ok(changed)
    }

    /// Build a feature-grouped read-only context snapshot for managed sessions.
    /// Groups multi-repo items belonging to the same feature while keeping
    /// per-item traceability, historical evidence, active owners, decisions,
    /// and one-time milestone/completion recaps separated from open tails.
    pub fn context_snapshot(
        &self,
        cfg: &Daily,
        now: i64,
        execution_enabled: bool,
    ) -> ContextSnapshot {
        #[derive(Default)]
        struct GroupAcc<'a> {
            list: String,
            name: String,
            acceptance: Option<String>,
            scope_class: &'static str,
            open_items: Vec<&'a Item>,
            recap_items: Vec<&'a Item>,
        }

        let mut groups: BTreeMap<String, GroupAcc<'_>> = BTreeMap::new();
        for item in self.open().chain(&self.recap) {
            let (feature_id, list, name, acceptance) = if let Some(t) = &item.tracking {
                let fid = format!(
                    "F-{}",
                    &stable_hex_hash(format!("{}\0{}", t.list, t.group).as_bytes())[..12]
                );
                (
                    fid,
                    t.list.clone(),
                    t.group.clone(),
                    Some(t.acceptance.clone()),
                )
            } else {
                (
                    format!("item-{}", item.id),
                    "会话跟进".to_owned(),
                    item.title.clone(),
                    None,
                )
            };
            let entry = groups.entry(feature_id).or_insert_with(|| GroupAcc {
                list,
                name,
                acceptance,
                scope_class: scope_class_for(item.tracking.as_ref(), item.stage),
                open_items: Vec::new(),
                recap_items: Vec::new(),
            });
            if scope_class_for(item.tracking.as_ref(), item.stage) == "backlog_deferred" {
                entry.scope_class = "backlog_deferred";
            }
            if item.status.closed() {
                entry.recap_items.push(item);
            } else {
                entry.open_items.push(item);
            }
        }

        let mut features = Vec::new();
        let mut all_recap = Vec::new();
        for (feature_id, acc) in groups {
            let mut repos = BTreeSet::new();
            let mut source_sessions = BTreeSet::new();
            let mut verified_history: Vec<VerifiedEvidence> = Vec::new();
            let mut active_owners: Vec<ActiveOwner> = Vec::new();
            let mut decisions: Vec<String> = Vec::new();
            let mut remaining_gaps: Vec<GapContext> = Vec::new();
            let mut settled_milestones: Vec<RecapEvent> = Vec::new();
            let mut baseline_shipped: Option<String> = None;
            let mut updated = 0i64;

            let all_items = acc.open_items.iter().chain(acc.recap_items.iter());
            for item in all_items {
                updated = updated.max(item.updated);
                if !item.source.project.is_empty() && item.source.project != "global" {
                    repos.insert(item.source.project.clone());
                }
                source_sessions.insert(item.source.key.clone());
                if let Some(t) = &item.tracking {
                    source_sessions.insert(t.session.clone());
                }
                for ev in &item.verified_history {
                    if !verified_history.iter().any(|e| e.summary == ev.summary) {
                        verified_history.push(ev.clone());
                    }
                }
                for dec in &item.decisions {
                    if !decisions.iter().any(|d| d == dec) {
                        decisions.push(dec.clone());
                    }
                }
                if item.stage == Some(DeliveryStage::BaselineShipped) && baseline_shipped.is_none()
                {
                    baseline_shipped = item
                        .milestones
                        .last()
                        .map(|m| m.summary.clone())
                        .or_else(|| Some(format!("{} 主体已上线共享 STG", acc.name)));
                }
            }

            for item in &acc.open_items {
                if let Some(owner) = &item.active_owner
                    && !active_owners
                        .iter()
                        .any(|o| o.peer == owner.peer && o.session_id == owner.session_id)
                {
                    active_owners.push(owner.clone());
                }
                remaining_gaps.push(GapContext {
                    id: item.id,
                    project: item.source.project.clone(),
                    ticket: item.ticket.clone(),
                    title: item.title.clone(),
                    next: item.next.clone(),
                    status: item.status,
                    due: item.due.clone(),
                    stage: item.stage,
                    source: item.source.key.clone(),
                });
            }

            let feature_done = acc.open_items.is_empty();
            for item in &acc.open_items {
                for ms in &item.milestones {
                    let event = RecapEvent {
                        event_key: ms.key.clone(),
                        feature_id: feature_id.clone(),
                        feature_done: false,
                        remaining_gaps: remaining_gaps.len(),
                        summary: ms.summary.clone(),
                        completed_at: ms.completed_at,
                    };
                    if !settled_milestones
                        .iter()
                        .any(|e| e.event_key == event.event_key)
                    {
                        settled_milestones.push(event);
                    }
                }
            }
            for item in &acc.recap_items {
                let kind = if item.status == Status::Cancelled {
                    "cancelled"
                } else {
                    "done"
                };
                let summary = if item.next.trim().is_empty() || item.next == "手动确认完成" {
                    item.title.clone()
                } else {
                    format!("{}（{}）", item.title, item.next)
                };
                let event = RecapEvent {
                    event_key: format!("{kind}:item-{}:{}", item.id, item.updated),
                    feature_id: feature_id.clone(),
                    feature_done,
                    remaining_gaps: remaining_gaps.len(),
                    summary,
                    completed_at: item.updated,
                };
                settled_milestones.push(event);
            }

            verified_history.sort_by_key(|e| e.recorded_at);
            if verified_history.len() > 6 {
                let excess = verified_history.len() - 6;
                verified_history.drain(..excess);
            }
            decisions.truncate(8);

            let delivery_status = if feature_done {
                if acc
                    .recap_items
                    .iter()
                    .all(|i| i.status == Status::Cancelled)
                {
                    "cancelled"
                } else {
                    "done"
                }
            } else if baseline_shipped.is_some()
                || !settled_milestones.is_empty()
                || !acc.recap_items.is_empty()
            {
                "partially_done"
            } else if acc.open_items.iter().any(|i| i.status == Status::Waiting) {
                "waiting"
            } else if acc.open_items.iter().any(|i| i.status == Status::Blocked) {
                "blocked"
            } else if acc.open_items.iter().any(|i| i.status == Status::Verifying) {
                "verifying"
            } else {
                "open"
            };

            all_recap.extend(settled_milestones.iter().cloned());
            features.push(FeatureContext {
                feature_id,
                name: acc.name,
                list: acc.list,
                scope_class: acc.scope_class.into(),
                acceptance: acc.acceptance,
                repos: repos.into_iter().collect(),
                delivery_status: delivery_status.into(),
                baseline_shipped,
                verified_history,
                active_owners,
                decisions,
                remaining_gaps,
                settled_milestones,
                source_sessions: source_sessions.into_iter().collect(),
                updated,
            });
        }
        features.sort_by_key(|f| std::cmp::Reverse(f.updated));

        let mut snapshot = ContextSnapshot {
            version: CONTEXT_SNAPSHOT_VERSION,
            revision: String::new(),
            as_of: now,
            utc_offset_minutes: cfg.utc_offset_minutes,
            execution_enabled,
            inbox_session: cfg.inbox_session.clone(),
            missed_peers: self
                .missed_peers
                .iter()
                .filter(|p| public_text(p, 150))
                .cloned()
                .collect(),
            features,
            recap: all_recap,
        };
        // Hash content independent of `as_of` so idle ticks do not churn revision.
        let content_key = serde_json::json!({
            "version": snapshot.version,
            "execution_enabled": snapshot.execution_enabled,
            "inbox_session": snapshot.inbox_session,
            "missed_peers": snapshot.missed_peers,
            "features": snapshot.features,
            "recap": snapshot.recap,
        });
        let raw = serde_json::to_vec(&content_key).unwrap_or_default();
        snapshot.revision = stable_hex_hash(&raw);
        snapshot
    }
}
