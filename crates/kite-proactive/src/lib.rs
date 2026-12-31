//! Scheduling rules for the Outline coordinator. No I/O or provider permissions here.
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, path::Path};

mod plan;
pub mod todos;
pub use plan::{Batch, Candidate, PLAN_MARKER, Source};
#[cfg(test)]
mod tests;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("invalid proactive configuration")]
    Config,
    #[error("missing or invalid schedule in the Auto-Dream response")]
    InvalidPlan,
    #[error("task not found or decision does not match the current stage and revision")]
    Decision,
    #[error("pending unpublished recap limit reached; sync Outline before closing more items")]
    RecapFull,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    #[default]
    Review,
    Auto,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Project {
    pub repo_root: String,
    pub base_ref: String,
    #[serde(default)]
    pub mode: Mode,
    pub scope: String,
    pub check: String,
    pub finish: String,
    #[serde(default)]
    pub finish_check: Option<String>,
    #[serde(default)]
    pub goal_ids: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub local_peer: String,
    #[serde(default)]
    pub activity_peers: Vec<String>,
    pub idle_minutes: u32,
    #[serde(default)]
    pub daily: Option<todos::Daily>,
    #[serde(default)]
    pub projects: BTreeMap<String, Project>,
}

fn valid_text(s: &str, max: usize) -> bool {
    !s.trim().is_empty() && s.len() <= max && !s.chars().any(char::is_control)
}

impl Config {
    pub fn validate(&self) -> Result<(), Error> {
        let peer = |s: &str| {
            valid_text(s, 128)
                && !s.starts_with('-')
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        };
        if !peer(&self.local_peer)
            || self.activity_peers.len() > 15
            || self.activity_peers.iter().any(|s| !peer(s))
            || !(1..=1440).contains(&self.idle_minutes)
            || self.projects.len() > 32
            || (self.projects.is_empty() && self.daily.is_none())
            || self.daily.as_ref().is_some_and(|d| !d.valid())
        {
            return Err(Error::Config);
        }
        for (name, p) in &self.projects {
            if !valid_text(name, 128)
                || !Path::new(&p.repo_root).is_absolute()
                || !valid_text(&p.repo_root, 4096)
                || !valid_text(&p.base_ref, 128)
                || p.base_ref.starts_with('-')
                || p.base_ref.contains(char::is_whitespace)
                || !valid_text(&p.scope, 2048)
                || !valid_text(&p.check, 1024)
                || !valid_text(&p.finish, 2048)
                || p.finish_check
                    .as_deref()
                    .is_some_and(|s| !valid_text(s, 1024))
                || p.goal_ids.len() > 32
                || p.goal_ids.iter().any(|s| !valid_text(s, 200))
            {
                return Err(Error::Config);
            }
        }
        Ok(())
    }
}

/// The most recent top-level Kite conversation is a conservative proxy for presence.
/// Never treat a missing observation as an idle host.
#[derive(Debug, Clone, Copy)]
pub enum Activity {
    Unknown,
    Busy,
    QuietSince(i64),
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Stage {
    Scheduled,
    Starting,
    Preparing,
    AwaitingApproval,
    Ready,
    SendingFinish,
    Finishing,
    Completed,
    Rejected,
    Blocked,
    Superseded,
}

impl Stage {
    pub fn terminal(&self) -> bool {
        matches!(self, Self::Completed | Self::Rejected | Self::Superseded)
    }

    pub fn running(&self) -> bool {
        matches!(self, Self::Preparing | Self::Finishing)
    }

    pub fn unconfirmed(&self) -> bool {
        matches!(self, Self::Starting | Self::SendingFinish)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Task {
    pub id: String,
    pub source: Source,
    pub task: String,
    pub verify: String,
    pub scheduled_for: i64,
    // Snapshot the authorization at intake. Edits cannot silently reroute or promote a task.
    pub project: Project,
    pub peer: String,
    pub stage: Stage,
    pub worktree: Option<String>,
    pub base_sha: Option<String>,
    pub session_id: Option<String>,
    pub turn_id: Option<String>,
    pub revision: Option<String>,
    pub detail: Option<String>,
}

impl Task {
    pub fn authorized(&self, config: &Config) -> bool {
        self.peer == config.local_peer
            && config.projects.get(&self.source.project) == Some(&self.project)
    }

    pub fn block(&mut self, reason: &str) {
        self.stage = Stage::Blocked;
        self.detail = Some(reason.into());
    }

    pub fn prepared(&mut self, revision: &str) {
        if self.stage != Stage::Preparing
            || !valid_sha(revision)
            || self.base_sha.as_deref().is_none_or(|base| base == revision)
        {
            self.block("invalid_revision");
            return;
        }
        self.revision = Some(revision.into());
        self.stage = match self.project.mode {
            Mode::Review => Stage::AwaitingApproval,
            Mode::Auto => Stage::Ready,
        };
        self.detail = None;
    }

    pub fn branch(&self) -> String {
        format!("kite/proactive-{}", self.id)
    }
}

pub fn valid_sha(s: &str) -> bool {
    s.len() == 40
        && s.bytes()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
}

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Schedule {
    pub tasks: Vec<Task>,
    #[serde(default)]
    pub board: todos::Board,
    /// A batch can include user-initiated CLI sessions outside the ACP catalog.
    #[serde(default)]
    pub last_request_batch_update: i64,
    pub(crate) goals: BTreeMap<String, String>,
    pub(crate) sequence: u64,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case", tag = "action", content = "value")]
pub enum Action {
    Observe(usize),
    Prepare(usize),
    Finish(usize),
    WaitUntil(i64),
    Busy,
    Unknown,
    Attention,
    Idle,
}

impl Schedule {
    pub fn decide(&mut self, id: &str, approve_revision: Option<&str>) -> Result<(), Error> {
        let task = self
            .tasks
            .iter_mut()
            .find(|t| t.id == id)
            .ok_or(Error::Decision)?;
        match approve_revision {
            Some(sha)
                if task.stage == Stage::AwaitingApproval
                    && valid_sha(sha)
                    && task.revision.as_deref() == Some(sha) =>
            {
                task.stage = Stage::Ready
            }
            None if !task.stage.running() && !task.stage.terminal() => task.stage = Stage::Rejected,
            _ => return Err(Error::Decision),
        }
        Ok(())
    }

    /// Poll an existing turn even when the user has returned. At most one new
    /// turn may start per tick. Do not turn an ambiguous write into a retry.
    pub fn next(&self, now: i64, config: &Config, activity: Activity) -> Action {
        if let Some(i) = self
            .tasks
            .iter()
            .position(|t| t.stage.running() || (t.stage.unconfirmed() && t.session_id.is_some()))
        {
            return Action::Observe(i);
        }
        if self.tasks.iter().any(|t| t.stage.unconfirmed()) {
            return Action::Attention;
        }
        let ready = self
            .tasks
            .iter()
            .position(|t| t.stage == Stage::Ready && t.authorized(config));
        let scheduled = self
            .tasks
            .iter()
            .enumerate()
            .filter(|(_, t)| t.stage == Stage::Scheduled && t.authorized(config))
            .min_by_key(|(_, t)| t.scheduled_for);
        let action = if let Some(i) = ready {
            Action::Finish(i)
        } else if let Some((i, task)) = scheduled {
            if task.scheduled_for > now {
                return Action::WaitUntil(task.scheduled_for);
            }
            Action::Prepare(i)
        } else if self.tasks.iter().any(|t| !t.stage.terminal()) {
            return Action::Attention;
        } else {
            return Action::Idle;
        };
        let quiet_secs = i64::from(config.idle_minutes) * 60;
        let earliest = self.last_request_batch_update.saturating_add(quiet_secs);
        if self.last_request_batch_update > 0 && earliest > now {
            return Action::WaitUntil(earliest);
        }
        match activity {
            Activity::Busy => Action::Busy,
            Activity::Unknown => Action::Unknown,
            Activity::QuietSince(at) => {
                let until = at.saturating_add(quiet_secs);
                if until > now {
                    Action::WaitUntil(until)
                } else {
                    action
                }
            }
        }
    }
}
