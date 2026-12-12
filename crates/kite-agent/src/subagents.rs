//! Shared subagent activity rules; native adapters publish only provider facts.
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Subagent {
    pub id: String,
    pub parent_id: String,
    pub name: String,
    pub task: String,
    pub status: String,
    pub updated_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AssociatedSession {
    pub host_id: String,
    pub session_id: String,
    pub machine: String,
    pub provider: String,
    pub connected: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AssociatedTask {
    pub activity: Subagent,
    pub session: Option<AssociatedSession>,
    pub delegation_policy: Option<String>,
    pub inherited_from_parent: bool,
    pub role: Option<String>,
    pub label: Option<String>,
}

impl From<Subagent> for AssociatedTask {
    fn from(activity: Subagent) -> Self {
        Self {
            activity,
            session: None,
            delegation_policy: None,
            inherited_from_parent: false,
            role: None,
            label: None,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkflowStageSummary {
    pub total: u32,
    pub running: u32,
    pub waiting_approval: u32,
    pub waiting_question: u32,
    pub completed: u32,
    pub failed: u32,
}

pub fn summarize_workflow(tasks: &[AssociatedTask]) -> Option<WorkflowStageSummary> {
    if tasks.is_empty() {
        return None;
    }
    let mut summary = WorkflowStageSummary {
        total: tasks.len().min(u32::MAX as usize) as u32,
        ..Default::default()
    };
    for task in tasks {
        match task.activity.status.as_str() {
            "working" | "starting" => summary.running = summary.running.saturating_add(1),
            "blocked" => summary.waiting_approval = summary.waiting_approval.saturating_add(1),
            "question" => summary.waiting_question = summary.waiting_question.saturating_add(1),
            "done" | "released" | "idle" => {
                summary.completed = summary.completed.saturating_add(1);
            }
            "failed" => summary.failed = summary.failed.saturating_add(1),
            _ => {}
        }
    }
    Some(summary)
}

pub fn delegated_status(connected: bool, archived: bool, status: &str) -> &str {
    if !connected {
        return "offline";
    }
    match status {
        "saved" if archived => "released",
        "saved" | "" => "unknown",
        value => value,
    }
}

impl From<kite_terminal::api::Subagent> for Subagent {
    fn from(value: kite_terminal::api::Subagent) -> Self {
        let status = match value.runtime_status.as_str() {
            "active" if value.active_flags.iter().any(|f| f == "waitingOnUserInput") => "question",
            "active" if value.active_flags.iter().any(|f| f == "waitingOnApproval") => "blocked",
            "active" => "working",
            "systemError" => "failed",
            _ => match value.last_outcome.as_deref() {
                Some("completed") => "done",
                Some("failed") => "failed",
                Some("aborted") => "stopped",
                _ if value.runtime_status == "idle" => "idle",
                _ => "unknown",
            },
        };
        Self {
            id: value.id,
            parent_id: value.parent_id,
            name: value.name,
            task: value.task,
            status: status.into(),
            updated_ms: value.updated_ms,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn runtime_facts_override_earlier_outcomes_and_unloaded_does_not_imply_running() {
        for (runtime, flag, outcome, expected) in [
            ("active", "", "completed", "working"),
            ("active", "waitingOnApproval", "failed", "blocked"),
            ("active", "waitingOnUserInput", "completed", "question"),
            ("systemError", "", "completed", "failed"),
            ("notLoaded", "", "completed", "done"),
            ("notLoaded", "", "failed", "failed"),
            ("notLoaded", "", "aborted", "stopped"),
            ("notLoaded", "", "", "unknown"),
            ("idle", "", "", "idle"),
        ] {
            let agent = Subagent::from(kite_terminal::api::Subagent {
                id: "child".into(),
                parent_id: "parent".into(),
                name: "Worker".into(),
                task: "research".into(),
                runtime_status: runtime.into(),
                active_flags: vec![flag.into()],
                last_outcome: Some(outcome.into()),
                updated_ms: 1,
            });
            assert_eq!(agent.status, expected, "{runtime}/{flag}/{outcome}");
        }
    }

    #[test]
    fn summarize_workflow_returns_none_when_empty_and_aggregates_all_stages() {
        assert_eq!(summarize_workflow(&[]), None);
        let mk = |id: &str, status: &str| {
            AssociatedTask::from(Subagent {
                id: id.into(),
                parent_id: "root".into(),
                name: id.into(),
                task: String::new(),
                status: status.into(),
                updated_ms: 1,
            })
        };
        let tasks = vec![
            mk("a", "working"),
            mk("b", "starting"),
            mk("c", "blocked"),
            mk("d", "question"),
            mk("e", "done"),
            mk("f", "released"),
            mk("g", "idle"),
            mk("h", "failed"),
            mk("i", "offline"),
            mk("j", "paused"),
            mk("k", "unknown"),
        ];
        assert_eq!(
            summarize_workflow(&tasks),
            Some(WorkflowStageSummary {
                total: 11,
                running: 2,
                waiting_approval: 1,
                waiting_question: 1,
                completed: 3,
                failed: 1,
            })
        );
    }
}
