//! Daily changes come from session evidence. Explicitly reviewed handoffs
//! can also add pre-existing work. Neither path grants execution.
use super::{Error, Source, valid_text};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const MARKER: &str = "KITE_TODOS_V1 ";
const MAX_OPEN: usize = 128;
const MAX_RECENT: usize = 48;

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

// Keep markup, absolute paths and likely secrets out of shared summaries.
// Session digests are redacted separately before the consolidation pass.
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
        ]
        .iter()
        .any(|s| lower.contains(s))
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
                || !valid_text(&row.quote, 480)
                || row.quote.chars().count() < 6
                || !evidence.contains(&row.quote)
                || (!ticket.is_empty()
                    && (ticket_label(&ticket).is_none() || !row.quote.contains(&ticket)))
            {
                return Err(Error::InvalidPlan);
            }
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
        Ok(())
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
            {
                return Err(Error::InvalidPlan);
            }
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
            };
            if let Some(old) = board.items.iter_mut().find(|i| i.id == id) {
                if old.status.closed() || old.source == *source {
                    continue;
                }
                if old.source.key == source.key
                    && old.source.revision.parse::<i64>().ok() > source.revision.parse::<i64>().ok()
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
        board.last_analysis = Some(now);
        *self = board;
        Ok(changed)
    }
}
