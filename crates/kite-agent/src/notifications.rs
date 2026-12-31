//! Persistent notification facts and transitions; no platform or delivery service.
use crate::fingerprint;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Completed,
    Attention,
    Question,
    Failed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum InteractionKind {
    Approval,
    Question,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct Interaction {
    pub kind: InteractionKind,
    pub id: String,
    #[serde(default, rename = "turnId", skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    pub command: Option<String>,
    pub cwd: Option<String>,
    pub question: Option<String>,
}

impl Interaction {
    pub fn valid(&self) -> bool {
        !self.id.is_empty()
            && self.id.len() <= 128
            && self.turn_id.as_ref().is_none_or(|id| id.len() <= 128)
            && self
                .command
                .as_ref()
                .is_none_or(|value| value.len() <= 16 * 1024)
            && self.cwd.as_ref().is_none_or(|value| value.len() <= 4096)
            && self
                .question
                .as_ref()
                .is_none_or(|value| value.len() <= 4096)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Event {
    pub id: String,
    pub sequence: u64,
    pub created_ms: i64,
    pub session_id: String,
    pub title: String,
    pub kind: Kind,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interaction: Option<Interaction>,
}
impl Event {
    pub fn valid(&self) -> bool {
        self.id.len() == 64
            && self.id.bytes().all(|b| b.is_ascii_hexdigit())
            && self.sequence > 0
            && !self.session_id.is_empty()
            && self.session_id.len() <= 128
            && self.title.len() <= 2048
            && self.source.len() <= 256
            && self.created_ms >= 0
            && self.interaction.as_ref().is_none_or(Interaction::valid)
    }
}
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Fact {
    pub session_id: String,
    pub title: String,
    pub source: String,
    pub status: String,
    pub revision: u64,
    pub questions: Vec<String>,
    pub questions_known: bool,
    pub lifecycle: bool,
    pub terminal: Option<Terminal>,
    pub interaction: Option<Interaction>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Terminal {
    pub id: String,
    pub kind: Kind,
}
pub fn terminal_from_controls(bytes: &[u8]) -> Option<Terminal> {
    bytes
        .split(|b| *b == b'\n')
        .filter_map(|line| serde_json::from_slice::<serde_json::Value>(line).ok())
        .filter_map(|record| {
            if record["type"] != "event_msg" {
                return None;
            }
            let kind = match record["payload"]["type"].as_str() {
                Some("task_complete") => {
                    if record["payload"]["failed"] == true
                        || record["payload"].get("error").is_some_and(|e| !e.is_null())
                    {
                        Kind::Failed
                    } else {
                        Kind::Completed
                    }
                }
                Some("task_aborted") => Kind::Failed,
                _ => return None,
            };
            let id = record["payload"]["turn_id"].as_str()?.to_owned();
            if id.is_empty() || id.len() > 128 {
                return None;
            }
            Some(Terminal { id, kind })
        })
        .next_back()
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Seen {
    source: String,
    status: String,
    working: bool,
    questions: Vec<String>,
    terminal: Option<String>,
    #[serde(default)]
    interaction: Option<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Ledger {
    version: u32,
    pub node_id: String,
    sequence: u64,
    seen: BTreeMap<String, Seen>,
    events: VecDeque<Event>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_reminder_day: Option<i64>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Page {
    pub node_id: String,
    pub cursor: String,
    pub reset: bool,
    pub more: bool,
    pub events: Vec<Event>,
}
impl Page {
    pub fn valid(&self) -> bool {
        if self.node_id.is_empty() || self.node_id.len() > 128 || self.events.len() > 64 {
            return false;
        }
        let prefix = format!("{}:", self.node_id);
        let Some(sequence) = self
            .cursor
            .strip_prefix(&prefix)
            .and_then(|s| s.parse::<u64>().ok())
        else {
            return false;
        };
        self.events
            .iter()
            .all(|e| e.valid() && e.sequence <= sequence)
            && self
                .events
                .windows(2)
                .all(|pair| pair[0].sequence < pair[1].sequence)
    }
}
impl Ledger {
    pub fn new(node_id: String) -> Self {
        Self {
            version: 1,
            node_id,
            sequence: 0,
            seen: BTreeMap::new(),
            events: VecDeque::new(),
            last_reminder_day: None,
        }
    }
    pub fn valid(&self, node: &str) -> bool {
        self.version == 1
            && self.node_id == node
            && self.seen.len() <= 1024
            && self.events.len() <= 512
            && self
                .events
                .iter()
                .all(|event| event.valid() && event.sequence <= self.sequence)
            && self.seen.iter().all(|(id, seen)| {
                !id.is_empty()
                    && id.len() <= 128
                    && seen.source.len() <= 256
                    && seen.status.len() <= 64
                    && seen.questions.len() <= 64
                    && seen.questions.iter().all(|q| q.len() <= 256)
            })
    }
    fn emit(
        &mut self,
        fact: &Fact,
        kind: Kind,
        source: &str,
        now: i64,
        interaction: Option<&Interaction>,
    ) {
        let id = fingerprint(&format!(
            "{}/{}/{}/{:?}/{source}",
            self.node_id, fact.session_id, fact.source, kind
        ));
        self.append(Event {
            id,
            sequence: self.sequence.saturating_add(1),
            created_ms: now,
            session_id: fact.session_id.clone(),
            title: fact.title.chars().take(160).collect(),
            kind,
            source: source.into(),
            interaction: interaction.cloned(),
        });
    }
    fn append(&mut self, event: Event) {
        if self.events.iter().any(|existing| existing.id == event.id) {
            return;
        }
        self.sequence = event.sequence;
        self.events.push_back(event);
        // Preserve the journal's size budget even when many approvals include commands.
        while self.events.len() > 512
            || self
                .events
                .iter()
                .filter_map(|event| event.interaction.as_ref())
                .map(|interaction| {
                    interaction.command.as_ref().map_or(0, String::len)
                        + interaction.question.as_ref().map_or(0, String::len)
                        + interaction.cwd.as_ref().map_or(0, String::len)
                })
                .sum::<usize>()
                > 256 * 1024
        {
            self.events.pop_front();
        }
    }
    /// The navigation target must have been observed in the top-level feed.
    /// An archived chat can stop producing live facts, but its daily digest
    /// is independent of the owner and never changes chat checkpoints.
    pub fn remind(&mut self, session_id: &str, day: i64, title: &str, now: i64) -> bool {
        if self.last_reminder_day.is_some_and(|d| day <= d)
            || title.is_empty()
            || title.len() > 512
            || title.chars().any(char::is_control)
            || !self.seen.contains_key(session_id)
        {
            return false;
        }
        let source = format!("auto-dream:{day}");
        self.append(Event {
            id: fingerprint(&format!("{}/{source}", self.node_id)),
            sequence: self.sequence.saturating_add(1),
            created_ms: now,
            session_id: session_id.into(),
            title: title.chars().take(160).collect(),
            kind: Kind::Attention,
            source,
            interaction: None,
        });
        self.last_reminder_day = Some(day);
        true
    }

    pub fn observe(&mut self, facts: &[Fact], now: i64) -> bool {
        let old_sequence = self.sequence;
        let old_seen = self.seen.clone();
        for fact in facts.iter().take(1024) {
            if fact.session_id.is_empty()
                || fact.session_id.len() > 128
                || fact.source.is_empty()
                || fact.source.len() > 256
                || fact.questions.len() > 64
                || fact.status.len() > 64
                || fact.questions.iter().any(|question| question.len() > 256)
            {
                continue;
            }
            let old = self
                .seen
                .get(&fact.session_id)
                .filter(|old| old.source == fact.source)
                .cloned();
            let state_changed = old.as_ref().is_none_or(|old| old.status != fact.status);
            if let (Some(old), Some(terminal)) = (&old, &fact.terminal)
                && old.terminal.as_deref() != Some(&terminal.id)
            {
                self.emit(fact, terminal.kind, &terminal.id, now, None);
            }
            let interaction = fact.interaction.as_ref().filter(|value| value.valid());
            let interaction_id = interaction.map(|value| {
                fingerprint(&format!(
                    "{:?}/{}/{}",
                    value.kind,
                    value.turn_id.as_deref().unwrap_or_default(),
                    value.id
                ))
            });
            if let (Some(interaction), Some(id)) = (interaction, &interaction_id)
                && old.as_ref().and_then(|old| old.interaction.as_ref()) != Some(id)
            {
                let kind = match interaction.kind {
                    InteractionKind::Approval => Kind::Attention,
                    InteractionKind::Question => Kind::Question,
                };
                self.emit(fact, kind, id, now, Some(interaction));
            }
            if state_changed {
                let transition = format!("{}:{}", fact.revision, self.sequence.saturating_add(1));
                match fact.status.as_str() {
                    "blocked" if interaction.is_none() => {
                        self.emit(fact, Kind::Attention, &transition, now, None)
                    }
                    "failed" | "error" => self.emit(fact, Kind::Failed, &transition, now, None),
                    "idle" | "done"
                        if !fact.lifecycle && old.as_ref().is_some_and(|old| old.working) =>
                    {
                        self.emit(fact, Kind::Completed, &transition, now, None)
                    }
                    _ => {}
                }
            }
            let questions = if fact.questions_known {
                fact.questions.clone()
            } else {
                old.as_ref()
                    .map(|old| old.questions.clone())
                    .unwrap_or_default()
            };
            for question in &questions {
                if question.len() <= 256
                    && !interaction.is_some_and(|pending| pending.kind == InteractionKind::Question)
                    && old
                        .as_ref()
                        .is_none_or(|old| !old.questions.contains(question))
                {
                    self.emit(fact, Kind::Question, question, now, None)
                }
            }
            self.seen.insert(
                fact.session_id.clone(),
                Seen {
                    source: fact.source.clone(),
                    status: fact.status.clone(),
                    working: fact.status == "working",
                    questions,
                    terminal: fact
                        .terminal
                        .as_ref()
                        .map(|t| t.id.clone())
                        .or_else(|| old.as_ref().and_then(|old| old.terminal.clone())),
                    interaction: interaction_id,
                },
            );
        }
        // Missing agents can be a transient list snapshot; retain their deduplication
        // checkpoints, evicting absent sessions only when capacity requires it.
        while self.seen.len() > 1024 {
            let remove = self
                .seen
                .keys()
                .find(|id| !facts.iter().any(|fact| &fact.session_id == *id))
                .cloned()
                .or_else(|| self.seen.keys().next().cloned());
            if let Some(id) = remove {
                self.seen.remove(&id);
            } else {
                break;
            }
        }
        old_sequence != self.sequence || self.seen != old_seen
    }
    pub fn page(&self, after: Option<&str>) -> Page {
        let prefix = format!("{}:", self.node_id);
        let requested = after
            .and_then(|value| value.strip_prefix(&prefix))
            .and_then(|value| value.parse::<u64>().ok());
        let reset = after.is_some() && requested.is_none_or(|sequence| sequence > self.sequence);
        let start = if reset || after.is_none() {
            self.sequence
        } else {
            requested.unwrap_or(self.sequence)
        };
        let events: Vec<_> = self
            .events
            .iter()
            .filter(|event| event.sequence > start)
            .take(64)
            .cloned()
            .collect();
        let cursor = events.last().map_or(self.sequence, |event| event.sequence);
        Page {
            node_id: self.node_id.clone(),
            cursor: format!("{}:{cursor}", self.node_id),
            reset: reset
                || self
                    .events
                    .front()
                    .is_some_and(|event| start < event.sequence.saturating_sub(1)),
            more: cursor < self.sequence,
            events,
        }
    }
    pub fn event(&self, id: &str) -> Option<Event> {
        self.events.iter().find(|event| event.id == id).cloned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fact(status: &str, revision: u64) -> Fact {
        Fact {
            session_id: "session".into(),
            title: "project".into(),
            source: "owner".into(),
            status: status.into(),
            revision,
            questions: Vec::new(),
            questions_known: true,
            lifecycle: false,
            terminal: None,
            interaction: None,
        }
    }
    #[test]
    fn delegated_requests_keep_the_original_details_and_dedupe_across_restart() {
        let mut journal = Ledger::new("node".into());
        let mut input = fact("blocked", 1);
        let approval = Interaction {
            kind: InteractionKind::Approval,
            id: "native-approval".into(),
            turn_id: Some("turn".into()),
            command: Some("bun run check".into()),
            cwd: Some("/owned/worktree".into()),
            question: None,
        };
        input.interaction = Some(approval.clone());
        assert!(journal.observe(&[input.clone()], 1));
        let mut journal: Ledger =
            serde_json::from_slice(&serde_json::to_vec(&journal).unwrap()).unwrap();
        assert!(!journal.observe(&[input.clone()], 2));
        let question = Interaction {
            kind: InteractionKind::Question,
            id: "native-question".into(),
            question: Some("Which workspace?".into()),
            command: None,
            ..approval.clone()
        };
        input.interaction = Some(question.clone());
        input.status = "question".into();
        assert!(journal.observe(&[input], 3));
        let page = journal.page(Some("node:0"));
        assert_eq!(page.events.len(), 2);
        assert_eq!(page.events[0].kind, Kind::Attention);
        assert_eq!(page.events[0].interaction.as_ref(), Some(&approval));
        assert_eq!(page.events[1].kind, Kind::Question);
        assert_eq!(page.events[1].interaction.as_ref(), Some(&question));
    }
    #[test]
    fn terminal_errors_emit_failed_notifications_once_across_reconnects() {
        let mut journal = Ledger::new("node".into());
        let mut input = fact("working", 1);
        input.lifecycle = true;
        journal.observe(&[input.clone()], 1);
        let controls = br#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"failed-turn","failed":true}}"#;
        input.status = "idle".into();
        input.terminal = terminal_from_controls(controls);
        journal.observe(&[input.clone()], 2);
        let bytes = serde_json::to_vec(&journal).unwrap();
        let mut restored: Ledger = serde_json::from_slice(&bytes).unwrap();
        restored.observe(&[input], 3);
        let events = restored.page(Some("node:0")).events;
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, Kind::Failed);
        assert_eq!(events[0].source, "failed-turn");
        for (payload, expected) in [
            (
                serde_json::json!({"type":"task_complete","turn_id":"raw","error":{"message":"at capacity"}}),
                Kind::Failed,
            ),
            (
                serde_json::json!({"type":"task_complete","turn_id":"success","error":null}),
                Kind::Completed,
            ),
            (
                serde_json::json!({"type":"task_complete","turn_id":"success","failed":false}),
                Kind::Completed,
            ),
            (
                serde_json::json!({"type":"task_aborted","turn_id":"aborted"}),
                Kind::Failed,
            ),
        ] {
            let bytes =
                serde_json::to_vec(&serde_json::json!({"type":"event_msg","payload":payload}))
                    .unwrap();
            assert_eq!(terminal_from_controls(&bytes).unwrap().kind, expected);
        }
    }
    #[test]
    fn idle_bootstrap_is_not_completion_but_work_to_idle_is() {
        let mut journal = Ledger::new("node".into());
        journal.observe(&[fact("idle", 0)], 1);
        assert!(journal.page(Some("node:0")).events.is_empty());
        journal.observe(&[fact("working", 1)], 2);
        journal.observe(&[fact("idle", 2)], 3);
        let page = journal.page(Some("node:0"));
        assert_eq!(page.events.len(), 1);
        assert_eq!(page.events[0].kind, Kind::Completed);
        assert!(journal.page(None).events.is_empty());
    }
    #[test]
    fn persisted_state_deduplicates_reconnects_and_tracks_new_questions() {
        let mut journal = Ledger::new("node".into());
        let mut input = fact("working", 1);
        input.questions = vec!["question".into()];
        journal.observe(&[input.clone()], 1);
        let bytes = serde_json::to_vec(&journal).unwrap();
        let mut restored: Ledger = serde_json::from_slice(&bytes).unwrap();
        assert!(restored.valid("node"));
        assert!(!restored.observe(&[input.clone()], 2));
        input.questions.push("another".into());
        restored.observe(&[input], 3);
        assert_eq!(restored.page(Some("node:0")).events.len(), 2);
    }
    #[test]
    fn source_replacement_does_not_fabricate_completion_or_accept_another_nodes_cursor() {
        let mut journal = Ledger::new("node".into());
        journal.observe(&[fact("working", 1)], 1);
        let mut next = fact("idle", 0);
        next.source = "new-owner".into();
        journal.observe(&[next], 2);
        assert!(journal.page(Some("node:0")).events.is_empty());
        assert!(journal.page(Some("other:10")).reset);
    }
    #[test]
    fn short_codex_turns_use_source_completion_and_do_not_notify_old_bootstrap_or_polling_twice() {
        let mut journal = Ledger::new("node".into());
        let mut input = fact("idle", 0);
        input.lifecycle = true;
        input.terminal = Some(Terminal {
            id: "old-turn".into(),
            kind: Kind::Completed,
        });
        journal.observe(&[input.clone()], 1);
        assert!(journal.page(Some("node:0")).events.is_empty());
        input.terminal = Some(Terminal {
            id: "new-turn".into(),
            kind: Kind::Completed,
        });
        journal.observe(&[input.clone()], 2);
        journal.observe(&[input.clone()], 3);
        assert_eq!(journal.page(Some("node:0")).events.len(), 1);
        input.status = "working".into();
        journal.observe(&[input.clone()], 4);
        input.status = "idle".into();
        journal.observe(&[input.clone()], 5);
        assert_eq!(journal.page(Some("node:0")).events.len(), 1);
        input.terminal = Some(Terminal {
            id: "third-turn".into(),
            kind: Kind::Failed,
        });
        journal.observe(&[input], 6);
        assert_eq!(journal.page(Some("node:1")).events[0].kind, Kind::Failed);
    }
    #[test]
    fn missing_snapshot_does_not_repeat_attention_and_zero_revision_cycles_remain_distinct() {
        let mut journal = Ledger::new("node".into());
        journal.observe(&[fact("blocked", 0)], 1);
        journal.observe(&[], 2);
        journal.observe(&[fact("blocked", 0)], 3);
        assert_eq!(journal.page(Some("node:0")).events.len(), 1);
        for _ in 0..2 {
            journal.observe(&[fact("working", 0)], 4);
            journal.observe(&[fact("idle", 0)], 5);
        }
        assert_eq!(journal.page(Some("node:0")).events.len(), 3);
    }
    #[test]
    fn retained_pages_are_bounded_ordered_and_bad_pages_rejected() {
        let mut journal = Ledger::new("node".into());
        for i in 0..600 {
            journal.observe(&[fact("working", i * 2)], 1);
            journal.observe(&[fact("idle", i * 2 + 1)], 2);
        }
        let page = journal.page(Some("node:0"));
        assert!(page.reset);
        assert!(page.more);
        assert!(page.valid());
        assert_eq!(page.events.len(), 64);
        let mut wrong = page.clone();
        wrong.events.reverse();
        assert!(!wrong.valid());
        wrong = page;
        wrong.cursor = "other:600".into();
        assert!(!wrong.valid());
        assert!(journal.valid("node"));
    }
}
