//! Global follow-up is independent of permission to run a project. Only a
//! session in the current batch can add evidence. A row never grants execution.
use super::{Error, Source, valid_text};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const MARKER: &str = "KITE_TODOS_V1 ";
const MAX_OPEN: usize = 48;
const MAX_RECENT: usize = 24;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Daily {
    pub utc_offset_minutes: i32,
    pub reminder_hour: Option<u8>,
    pub inbox_session: Option<String>,
}

impl Daily {
    pub fn valid(&self) -> bool {
        (-720..=840).contains(&self.utc_offset_minutes)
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
    pub title: String,
    pub next: String,
    pub status: Status,
    pub due: Option<String>,
    pub updated: i64,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Change {
    id: Option<u64>,
    source: String,
    title: String,
    next: String,
    status: Status,
    due: Option<String>,
}

#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Board {
    pub items: Vec<Item>,
    sequence: u64,
    pub last_analysis: Option<i64>,
    pub last_reminder_day: Option<i64>,
    pub document_id: Option<String>,
    pub url: Option<String>,
    pub revision: Option<String>,
    pub synced_hash: Option<String>,
    pub retry_after: i64,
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
    pub fn open(&self) -> impl Iterator<Item = &Item> {
        self.items.iter().filter(|item| !item.status.closed())
    }

    pub fn close(&mut self, id: u64, now: i64) -> Result<(), Error> {
        let item = self
            .items
            .iter_mut()
            .find(|row| row.id == id && !row.status.closed())
            .ok_or(Error::Decision)?;
        item.status = Status::Done;
        item.next = "手动确认完成".into();
        item.updated = now;
        self.prune();
        Ok(())
    }

    fn prune(&mut self) {
        self.items
            .sort_by_key(|item| (item.status.closed(), std::cmp::Reverse(item.updated)));
        self.items.truncate(self.open().count() + MAX_RECENT);
    }

    /// Parse a bounded delta atomically. Missing rows survive quiet days and
    /// partial peer outages. Existing IDs are stable across subsequent sessions.
    pub fn reconcile(
        &mut self,
        output: &str,
        evidence: &BTreeMap<String, Source>,
        now: i64,
    ) -> Result<usize, Error> {
        let mut lines = output.lines().filter_map(|s| s.trim().strip_prefix(MARKER));
        let raw = lines
            .next()
            .filter(|s| s.len() <= 32768 && lines.next().is_none())
            .ok_or(Error::InvalidPlan)?;
        let changes: Vec<Change> = serde_json::from_str(raw).map_err(|_| Error::InvalidPlan)?;
        if changes.len() > 24 {
            return Err(Error::InvalidPlan);
        }
        let mut board = self.clone();
        let mut seen = BTreeSet::new();
        for c in changes {
            let source = evidence.get(&c.source).ok_or(Error::InvalidPlan)?;
            if !public_text(&c.title, 180)
                || !public_text(&c.next, 300)
                || c.due.as_deref().is_some_and(|d| !valid_date(d))
            {
                return Err(Error::InvalidPlan);
            }
            let title = c.title.trim();
            let matching = board
                .items
                .iter()
                .find(|i| i.source.project == source.project && i.title.eq_ignore_ascii_case(title))
                .map(|i| i.id);
            let id = match (c.id, matching) {
                (Some(id), Some(other)) if id != other => return Err(Error::InvalidPlan),
                (Some(id), _) | (None, Some(id)) => id,
                (None, None) if !c.status.closed() => {
                    board.sequence += 1;
                    board.sequence
                }
                _ => return Err(Error::InvalidPlan),
            };
            if !seen.insert(id) {
                return Err(Error::InvalidPlan);
            }
            let row = Item {
                id,
                source: source.clone(),
                title: title.into(),
                next: c.next.trim().into(),
                status: c.status,
                due: c.due,
                updated: now,
            };
            if let Some(old) = board.items.iter_mut().find(|i| i.id == id) {
                if old.source.project != source.project {
                    return Err(Error::InvalidPlan);
                }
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
        }
        if board.open().count() > MAX_OPEN {
            return Err(Error::InvalidPlan);
        }
        board.prune();
        board.last_analysis = Some(now);
        *self = board;
        Ok(seen.len())
    }
}
