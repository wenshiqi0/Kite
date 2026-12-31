use super::{Config, Error, Schedule, Stage, Task, valid_text};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub const PLAN_MARKER: &str = "KITE_SCHEDULE_V1 ";
const MAX_PER_BATCH: usize = 3;
const MAX_PENDING: usize = 12;
const MAX_HISTORY: usize = 128;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Source {
    pub key: String,
    pub project: String,
    pub revision: String,
    pub outline_id: Option<String>,
}

/// A model can propose work and timing, never an executable, policy, path or peer.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Candidate {
    pub source: String,
    pub task: String,
    pub verify: String,
    pub delay_minutes: u16,
}

#[derive(Default)]
pub struct Batch {
    sources: BTreeMap<String, Source>,
    goals: BTreeMap<String, String>,
}

impl Batch {
    pub fn insert(&mut self, source: Source) {
        if source.key.starts_with("outline:") {
            self.goals
                .insert(source.key.clone(), source.revision.clone());
        }
        self.sources.insert(source.key.clone(), source);
    }

    pub fn new_goals(&self, schedule: &Schedule) -> bool {
        self.goals
            .iter()
            .any(|(key, rev)| schedule.goals.get(key) != Some(rev))
    }

    /// Only show the model keys it can use. Prioritize new user requests
    /// and changed goals over re-examining goals seen in an earlier batch.
    pub fn select(&mut self, schedule: &Schedule) -> impl Iterator<Item = &Source> {
        self.sources.retain(|_, s| {
            !schedule.tasks.iter().any(|t| {
                t.source == *s
                    || (t.source.key == s.key && !t.stage.terminal() && t.stage != Stage::Scheduled)
            })
        });
        let mut keys: Vec<_> = self.sources.keys().cloned().collect();
        keys.sort_by_key(|key| match self.goals.get(key) {
            None => 0,
            Some(rev) if schedule.goals.get(key) != Some(rev) => 1,
            _ => 2,
        });
        for key in keys.iter().skip(48) {
            self.sources.remove(key);
            if schedule.goals.get(key) != self.goals.get(key) {
                self.goals.remove(key);
            }
        }
        self.sources.values()
    }

    pub fn parse(&self, output: &str) -> Result<Vec<Candidate>, Error> {
        let raw = output
            .trim_end()
            .lines()
            .last()
            .and_then(|s| s.strip_prefix(PLAN_MARKER))
            .filter(|s| s.len() <= 16384)
            .ok_or(Error::InvalidPlan)?;
        let entries: Vec<Candidate> = serde_json::from_str(raw).map_err(|_| Error::InvalidPlan)?;
        let mut keys = BTreeSet::new();
        if entries.len() > MAX_PER_BATCH
            || entries.iter().any(|c| {
                !self.sources.contains_key(&c.source)
                    || !keys.insert(&c.source)
                    || !valid_text(&c.task, 1600)
                    || !valid_text(&c.verify, 1200)
                    || c.delay_minutes > 1440
            })
        {
            return Err(Error::InvalidPlan);
        }
        Ok(entries)
    }

    /// Reconcile against the post-sync source set, not the model's claims.
    /// A changed goal is eligible again on the next run. Do not invalidate a
    /// session merely because incremental harvesting omitted it.
    pub fn accept(
        &self,
        current: &Batch,
        schedule: &mut Schedule,
        config: &Config,
        candidates: Vec<Candidate>,
        now: i64,
    ) -> usize {
        for t in &mut schedule.tasks {
            if t.stage == Stage::Scheduled
                && (t.source.key.starts_with("outline:")
                    || current.sources.contains_key(&t.source.key))
                && current.sources.get(&t.source.key) != Some(&t.source)
            {
                t.stage = Stage::Superseded;
            }
        }
        schedule.goals = self.goals.clone();
        let mut added = 0;
        let mut pending = schedule
            .tasks
            .iter()
            .filter(|t| !t.stage.terminal())
            .count();
        for c in candidates {
            let Some(source) = self.sources.get(&c.source) else {
                continue;
            };
            let Some(project) = config.projects.get(&source.project) else {
                continue;
            };
            if current.sources.get(&c.source) != Some(source)
                || schedule.tasks.iter().any(|t| {
                    t.source == *source || (t.source.key == source.key && !t.stage.terminal())
                })
            {
                continue;
            }
            if pending >= MAX_PENDING {
                schedule.goals.remove(&c.source);
                continue;
            }
            schedule.sequence += 1;
            schedule.tasks.push(Task {
                id: format!("{now}-{}", schedule.sequence),
                source: source.clone(),
                task: c.task,
                verify: c.verify,
                scheduled_for: now.saturating_add(i64::from(c.delay_minutes) * 60),
                project: project.clone(),
                peer: config.local_peer.clone(),
                stage: Stage::Scheduled,
                worktree: None,
                base_sha: None,
                session_id: None,
                turn_id: None,
                revision: None,
                detail: None,
            });
            pending += 1;
            added += 1;
        }
        let mut excess = schedule.tasks.len().saturating_sub(MAX_HISTORY);
        schedule.tasks.retain(|t| {
            if excess > 0 && t.stage.terminal() {
                excess -= 1;
                false
            } else {
                true
            }
        });
        added
    }
}
