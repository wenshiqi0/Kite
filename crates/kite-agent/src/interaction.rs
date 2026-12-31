//! Live app-server interaction state. Requests are correlated to one thread and turn.
use crate::{Approval, Choice, composer::Error, fingerprint};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Activity {
    #[default]
    Idle,
    Sending,
    Thinking,
    Tool,
    Responding,
    Waiting,
    Failed,
}
#[derive(Clone, Debug, Deserialize)]
pub struct OptionItem {
    pub label: String,
    pub description: String,
}
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Question {
    pub id: String,
    pub header: String,
    pub question: String,
    #[serde(default)]
    pub is_other: bool,
    #[serde(default)]
    pub is_secret: bool,
    #[serde(default, alias = "is_multi_select")]
    pub is_multi_select: bool,
    pub options: Option<Vec<OptionItem>>,
}
#[derive(Clone, Debug)]
pub struct QuestionPrompt {
    pub id: String,
    pub questions: Vec<Question>,
    pub blocking: bool,
}
impl QuestionPrompt {
    /// Called after transport validation succeeds; secrets never enter display history.
    pub fn reply_records(&self, answers: &[Answer]) -> Vec<crate::QuestionReply> {
        self.questions
            .iter()
            .filter_map(|q| {
                let answer = answers.iter().find(|a| a.question_id == q.id)?;
                Some(crate::QuestionReply {
                    id: q.id.clone(),
                    question: q.question.clone(),
                    answer: if q.is_secret {
                        "••••".into()
                    } else {
                        answer.value.trim().into()
                    },
                })
            })
            .collect()
    }
}
#[derive(Clone, Debug)]
pub struct Answer {
    pub question_id: String,
    pub value: String,
}
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StreamedMessage {
    pub id: String,
    pub text: String,
    pub intermediate: bool,
    pub turn: u64,
    pub active: bool,
    /// Monotonic revision emitted by Owner (`streamRevision`) for versioned
    /// stale-checkpoint vs newer-record dominance (B-5/B-8).
    pub stream_revision: Option<u64>,
    /// Explicit finality emitted by Owner (`streamFinal`): `true` only for final
    /// `item/completed` records; `false` for `item/started`/`updated`/`delta`/`resume`.
    pub stream_final: bool,
    /// Whether this live message hit the 512 KiB streaming cap.
    pub capped: bool,
    /// Whether this unversioned message was explicitly marked `replace: true`.
    pub replaced: bool,
}

/// Single authoritative dominance rule shared by `retire_confirmed_streamed` and
/// `upgrade_live_checkpoint` for same-ID persisted vs live messages (B-5/B-8).
///
/// When either side carries explicit version metadata (`stream_revision` or explicit
/// `stream_final`), dominance is decided strictly by `(final, revision)`:
/// - Final persisted (`true`) always dominates non-final live (`false`), even when shorter
///   or when live is capped (solves disconnect rewrite & shorter final after cap).
/// - Final live (`true`) always dominates non-final checkpoint (`false`).
/// - Same finality compares `stream_revision` strictly (solves shortened prefix `fir` vs
///   stale `first` and equal-length `524,288 b` vs replaced `524,288 a` + 1 B capped).
/// - Equal `(final, revision)`:
///   - Two `final` records: persisted always confirms and supersedes its live completion frame
///     (even when Markdown/native image projection makes projected text shorter than raw live text).
///   - Two non-`final` checkpoints: compare `persisted.stream_raw_bytes.unwrap_or(p_len) >= l_len`
///     so projected attachment checkpoints match their own live text while a genuinely shorter late
///     checkpoint (e.g. `480,000 B < 524,288 B` expanded capped preview) never shrinks.
///
/// Legacy/native streams without any revision or explicit `stream_final` fall back cleanly
/// to the existing prefix/length rule.
pub fn persisted_dominates_live(persisted: &crate::Item, live: &StreamedMessage) -> bool {
    let p_rev = persisted.stream_revision;
    let l_rev = live.stream_revision;
    let versioned = p_rev.is_some() || l_rev.is_some() || persisted.stream_final.is_some();
    let p_text = persisted.text();
    let p_len = p_text.len();
    let p_effective_len = persisted.stream_raw_bytes.unwrap_or(p_len);
    let l_len = live.text.len();
    if versioned {
        let p_final = persisted.is_stream_final();
        let l_final = live.stream_final;
        if p_final && !l_final {
            return true;
        }
        if !p_final && l_final {
            return false;
        }
        return match (p_rev, l_rev) {
            (Some(pr), Some(lr)) if pr > lr => true,
            (Some(pr), Some(lr)) if pr < lr => false,
            (Some(_), Some(_)) => {
                if p_final {
                    // Canonical finalized persisted record always confirms and supersedes its
                    // live completion frame on an equal `(final=true, rev=N)` tie (B-8).
                    true
                } else {
                    // Two non-final checkpoints at equal revision: compare against raw
                    // pre-projection bytes when present so projected attachment checkpoints
                    // match their own live text while shorter late checkpoints never shrink (B-8).
                    p_effective_len >= l_len
                }
            }
            (Some(_), None) => true,
            (None, Some(_)) => false,
            (None, None) => {
                if p_final {
                    true
                } else if live.replaced && p_text != live.text {
                    false
                } else {
                    p_effective_len >= l_len
                }
            }
        };
    }
    if live.replaced {
        p_text == live.text || (p_len > l_len && p_text.starts_with(live.text.as_str()))
    } else {
        !(l_len > p_len && live.text.starts_with(p_text.as_str()))
    }
}
const STREAM_MESSAGE_MAX_BYTES: usize = 512 * 1024;
const STREAM_TOTAL_MAX_BYTES: usize = 2 * 1024 * 1024;
const STREAM_MESSAGES_LIMIT: usize = 32;
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TurnOutcome {
    Completed,
    Interrupted,
    Failed,
}
#[derive(Clone)]
struct LiveMessage {
    id: String,
    text: Arc<String>,
    intermediate: bool,
    complete_prefix: bool,
    analysis: bool,
    capped: bool,
    completed: bool,
    replaced: bool,
    stream_revision: Option<u64>,
    stream_final: bool,
    turn: u64,
}
#[derive(Clone)]
struct PendingQuestion {
    raw_id: Option<Value>,
    turn: String,
    prompt: QuestionPrompt,
}
#[derive(Clone)]
struct PendingApproval {
    raw_id: Value,
    turn: String,
    approval: Approval,
    decisions: Vec<Value>,
}
#[derive(Clone)]
struct LiveToolEntry {
    id: String,
    tool: crate::Tool,
    running: bool,
}

#[derive(Clone, Default)]
pub struct RuntimeState {
    pub activity: Activity,
    pub error: Option<String>,
    failure_item_id: Option<String>,
    questions: Vec<PendingQuestion>,
    approval: Option<PendingApproval>,
    answered_async: Vec<String>,
    messages: Vec<LiveMessage>,
    live_tools: Vec<LiveToolEntry>,
    active_tool: Option<crate::ToolActivity>,
    turn_intent: Option<String>,
    saw_turn_start: bool,
    current_turn: u64,
    active_turn_id: Option<String>,
    last_outcome: Option<TurnOutcome>,
    turn_revision: u64,
    stream_revision: u64,
    history_revision: u64,
}
pub(crate) fn error_details(value: &Value) -> Option<String> {
    let message = value["message"].as_str()?.trim();
    if message.is_empty() {
        return None;
    }
    let code = value["codexErrorInfo"]
        .as_str()
        .or_else(|| value["codex_error_info"].as_str())
        .or_else(|| value["code"].as_str());
    let text = match code.filter(|code| !code.is_empty()) {
        Some(code) => format!("{code}: {message}"),
        None => message.to_owned(),
    };
    Some(text.chars().take(2048).collect())
}
impl RuntimeState {
    pub fn turn_revision(&self) -> u64 {
        self.turn_revision
    }
    pub fn failure_item_id(&self) -> Option<&str> {
        self.failure_item_id.as_deref()
    }
    pub fn stream_revision(&self) -> u64 {
        self.stream_revision
    }
    pub fn history_revision(&self) -> u64 {
        self.history_revision
    }
    pub fn active_tool(&self) -> Option<crate::ToolActivity> {
        self.active_tool.clone()
    }
    pub fn turn_intent(&self) -> Option<String> {
        self.turn_intent.clone()
    }
    fn tool_from_live_item(item: &Value) -> Option<crate::Tool> {
        let item_type = item["type"].as_str()?;
        let is_tool = matches!(
            item_type,
            "commandExecution"
                | "fileChange"
                | "mcpToolCall"
                | "dynamicToolCall"
                | "customToolCall"
                | "webSearch"
                | "imageView"
                | "imageGeneration"
                | "collabAgentToolCall"
        );
        if !is_tool {
            return None;
        }
        let name = if let Some(n) = item["name"].as_str().filter(|s| !s.trim().is_empty()) {
            n.to_owned()
        } else {
            match item_type {
                "mcpToolCall" => match (item["server"].as_str(), item["tool"].as_str()) {
                    (Some(s), Some(t)) if !s.is_empty() && !t.is_empty() => {
                        format!("mcp__{s}__{t}")
                    }
                    (_, Some(t)) if !t.is_empty() => t.to_owned(),
                    _ => "mcpToolCall".into(),
                },
                "dynamicToolCall" | "collabAgentToolCall" => item["tool"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .unwrap_or(item_type)
                    .to_owned(),
                _ => item_type.to_owned(),
            }
        };
        let arguments = if let Some(raw) = item["arguments"].as_str() {
            raw.to_owned()
        } else if item["arguments"].is_object() {
            item["arguments"].to_string()
        } else if let Some(raw) = item["input"].as_str() {
            raw.to_owned()
        } else {
            let mut obj = serde_json::Map::new();
            for key in [
                "command",
                "cmd",
                "CommandLine",
                "cwd",
                "workdir",
                "description",
                "query",
                "path",
                "url",
                "changes",
                "commandActions",
                "prompt",
                "toolSummary",
                "tool_summary",
            ] {
                if let Some(v) = item.get(key)
                    && !v.is_null()
                {
                    obj.insert(key.into(), v.clone());
                }
            }
            if obj.is_empty() {
                String::new()
            } else {
                Value::Object(obj).to_string()
            }
        };
        let title = item["title"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned);
        let kind = item["kind"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned);
        let locations = crate::extract_tool_locations(&item["locations"]);
        let output = item["aggregatedOutput"]
            .as_str()
            .or_else(|| item["output"].as_str())
            .unwrap_or_default()
            .to_owned();
        Some(crate::Tool {
            name,
            arguments,
            output,
            title,
            kind,
            locations,
            complete: false,
            failed: item["status"] == "failed",
            computer: crate::computer(item["name"].as_str().unwrap_or(item_type)),
            ..Default::default()
        })
    }
    fn recompute_active_tool(&mut self) {
        if self.live_tools.is_empty() {
            self.active_tool = None;
            return;
        }
        let items: Vec<crate::Item> = self
            .live_tools
            .iter()
            .map(|entry| {
                crate::Item::new(
                    entry.id.clone(),
                    crate::Role::Tool,
                    vec![crate::Block::Tool(entry.tool.clone())],
                )
            })
            .collect();
        let projected = crate::project_tool_activities(&items, true);
        // Prefer the most recently started running substantive (non-hidden, non-wait) tool,
        // falling back to a running wait tool (which carries resolved origin target).
        let running_substantive = self.live_tools.iter().rev().find_map(|entry| {
            if !entry.running {
                return None;
            }
            let act = projected.get(&entry.id)?;
            (!act.hidden && !act.kind.is_wait()).then(|| act.clone())
        });
        let running_any = running_substantive.or_else(|| {
            self.live_tools.iter().rev().find_map(|entry| {
                if !entry.running {
                    return None;
                }
                let act = projected.get(&entry.id)?;
                (!act.hidden).then(|| act.clone())
            })
        });
        self.active_tool = running_any;
        if let Some(intent) = crate::derive_turn_intent(&items) {
            self.turn_intent = Some(intent);
        }
    }
    fn ingest_tool_live(&mut self, item: &Value, running: bool) -> bool {
        let Some(mut tool) = Self::tool_from_live_item(item) else {
            return false;
        };
        let id = item["id"]
            .as_str()
            .or_else(|| item["call_id"].as_str())
            .filter(|s| !s.is_empty() && s.len() <= 256)
            .map(str::to_owned)
            .unwrap_or_else(|| format!("live-tool-{}", self.live_tools.len()));
        tool.complete = !running;
        if let Some(existing) = self.live_tools.iter_mut().find(|e| e.id == id) {
            if !tool.name.is_empty() && tool.name != "tool" {
                existing.tool.name = tool.name;
            }
            if !tool.arguments.is_empty() && tool.arguments != "{}" {
                existing.tool.arguments = tool.arguments;
            }
            if tool.title.is_some() {
                existing.tool.title = tool.title;
            }
            if tool.kind.is_some() {
                existing.tool.kind = tool.kind;
            }
            if !tool.locations.is_empty() {
                existing.tool.locations = tool.locations;
            }
            if !tool.output.is_empty() {
                existing.tool.output = tool.output;
            }
            existing.tool.complete |= !running;
            existing.tool.failed |= tool.failed;
            existing.running = running;
        } else {
            if self.live_tools.len() >= 64 {
                if let Some(pos) = self.live_tools.iter().position(|e| !e.running) {
                    self.live_tools.remove(pos);
                } else {
                    self.live_tools.remove(0);
                }
            }
            self.live_tools.push(LiveToolEntry { id, tool, running });
        }
        self.recompute_active_tool();
        true
    }
    fn clear_live_tools(&mut self) {
        self.live_tools.clear();
        self.active_tool = None;
        self.turn_intent = None;
    }
    pub fn streamed_messages(&self) -> Vec<StreamedMessage> {
        let turn_active = !matches!(self.activity, Activity::Idle | Activity::Failed);
        self.messages
            .iter()
            .filter(|m| !m.analysis && m.complete_prefix && !m.text.trim().is_empty())
            .map(|m| StreamedMessage {
                id: m.id.clone(),
                text: m.text.as_ref().clone(),
                intermediate: m.intermediate,
                turn: m.turn,
                active: turn_active && !m.completed && m.turn == self.current_turn,
                stream_revision: m.stream_revision,
                stream_final: m.stream_final,
                capped: m.capped,
                replaced: m.replaced && !m.capped,
            })
            .collect()
    }
    fn bump_stream(&mut self) {
        self.stream_revision = self.stream_revision.wrapping_add(1);
    }
    fn bump_history(&mut self) {
        self.history_revision = self.history_revision.wrapping_add(1);
        self.bump_stream();
    }
    fn message_text(item: &Value) -> String {
        item["text"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| crate::codex_message_text(&item["content"]))
    }
    fn message_intermediate(item: &Value) -> bool {
        item["phase"] == "commentary" || item["channel"] == "commentary"
    }
    fn valid_message_id(id: Option<&str>) -> Option<&str> {
        id.filter(|s| !s.is_empty() && s.len() <= 256)
    }
    fn mark_all_completed(&mut self) {
        for message in &mut self.messages {
            message.completed = true;
        }
    }
    fn prune_for_new_turn(&mut self) {
        self.mark_all_completed();
        match self.last_outcome {
            Some(TurnOutcome::Interrupted | TurnOutcome::Failed) => {
                self.messages.clear();
            }
            Some(TurnOutcome::Completed) | None => {
                // Keep only the immediately preceding turn until persisted history catches up.
                let keep_turn = self.current_turn;
                self.messages.retain(|m| m.turn == keep_turn);
            }
        }
    }
    fn enforce_message_budget(&mut self, protect_id: &str) {
        while self.messages.len() > STREAM_MESSAGES_LIMIT
            || self.messages.iter().map(|m| m.text.len()).sum::<usize>() > STREAM_TOTAL_MAX_BYTES
        {
            let Some(index) = self.messages.iter().position(|m| m.id != protect_id) else {
                break;
            };
            self.messages.remove(index);
        }
    }
    fn upsert_message(&mut self, id: &str) -> &mut LiveMessage {
        if let Some(index) = self.messages.iter().position(|m| m.id == id) {
            return &mut self.messages[index];
        }
        let turn = self.current_turn;
        self.messages.push(LiveMessage {
            id: id.to_owned(),
            text: Arc::default(),
            intermediate: false,
            complete_prefix: false,
            analysis: false,
            capped: false,
            completed: false,
            replaced: false,
            stream_revision: None,
            stream_final: false,
            turn,
        });
        self.enforce_message_budget(id);
        let index = self
            .messages
            .iter()
            .position(|m| m.id == id)
            .expect("inserted message must exist");
        &mut self.messages[index]
    }
    fn ingest_message_start(&mut self, item: &Value) -> bool {
        let Some(id) = Self::valid_message_id(item["id"].as_str()) else {
            return false;
        };
        let analysis = item["phase"] == "analysis";
        let intermediate = Self::message_intermediate(item);
        let explicitly_capped = item["capped"].as_bool() == Some(true);
        let authoritative_replace = item["replace"].as_bool() == Some(true);
        let incoming_rev = item["streamRevision"].as_u64();
        let incoming_final = item["streamFinal"].as_bool();
        let text = Self::message_text(item);
        let mut hit_cap = false;
        if let Some(entry) = self.messages.iter_mut().find(|m| m.id == id) {
            // Ignore stale out-of-order frames whose explicit version is older than what we hold.
            if entry.stream_final && incoming_final == Some(false) {
                return false;
            }
            if let (Some(cur), Some(next)) = (entry.stream_revision, incoming_rev)
                && next < cur
            {
                return false;
            }
            let newer_revision = match (entry.stream_revision, incoming_rev) {
                (Some(cur), Some(next)) => next > cur,
                (None, Some(_)) => true,
                _ => false,
            };
            entry.analysis = analysis;
            entry.intermediate = intermediate;
            entry.completed = false;
            entry.turn = self.current_turn;
            if analysis {
                entry.complete_prefix = false;
                entry.capped = false;
                entry.replaced = false;
                entry.text = Arc::default();
            } else if explicitly_capped {
                if entry.text.is_empty() {
                    entry.complete_prefix = false;
                }
                if newer_revision && !text.is_empty() && text.len() <= STREAM_MESSAGE_MAX_BYTES {
                    entry.text = Arc::new(text);
                    entry.complete_prefix = true;
                    if let Some(rev) = incoming_rev {
                        entry.stream_revision =
                            Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
                    }
                }
                // Do NOT advance `stream_revision`/`stream_final` when capped text was discarded (B-8).
                hit_cap = !entry.capped;
                entry.capped = true;
                entry.replaced = false;
            } else if authoritative_replace || (newer_revision && !text.is_empty()) {
                // Explicit mid-stream correction (`item.replace == true` or strictly newer
                // `streamRevision`, B-5/B-8): replace even when shorter than previous text.
                if text.len() <= STREAM_MESSAGE_MAX_BYTES {
                    if authoritative_replace || !entry.capped || text.len() >= entry.text.len() {
                        entry.text = Arc::new(text);
                        entry.complete_prefix = true;
                        entry.capped = false;
                        if authoritative_replace {
                            entry.replaced = true;
                        }
                        if let Some(rev) = incoming_rev {
                            entry.stream_revision =
                                Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
                        }
                        if let Some(fin) = incoming_final {
                            entry.stream_final |= fin;
                        }
                    }
                } else {
                    if entry.text.is_empty() {
                        entry.complete_prefix = false;
                    }
                    // Freeze version when oversized text is discarded (B-8).
                    hit_cap = !entry.capped;
                    entry.capped = true;
                    entry.replaced = false;
                }
            } else if !text.is_empty() {
                if text.len() <= STREAM_MESSAGE_MAX_BYTES {
                    if entry.text.is_empty() || text.len() >= entry.text.len() {
                        entry.text = Arc::new(text);
                        if let Some(rev) = incoming_rev {
                            entry.stream_revision =
                                Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
                        }
                        if let Some(fin) = incoming_final {
                            entry.stream_final |= fin;
                        }
                    }
                    entry.complete_prefix = true;
                    entry.capped = false;
                } else {
                    if entry.text.is_empty() {
                        entry.complete_prefix = false;
                    }
                    hit_cap = !entry.capped;
                    entry.capped = true;
                    entry.replaced = false;
                }
            } else if !entry.complete_prefix && entry.text.is_empty() {
                entry.complete_prefix = true;
                entry.capped = false;
                if let Some(rev) = incoming_rev {
                    entry.stream_revision =
                        Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
                }
                if let Some(fin) = incoming_final {
                    entry.stream_final |= fin;
                }
            }
            self.enforce_message_budget(id);
            return hit_cap;
        }
        let capped = !analysis && (explicitly_capped || text.len() > STREAM_MESSAGE_MAX_BYTES);
        let complete_prefix = !analysis && !capped;
        let entry = self.upsert_message(id);
        entry.analysis = analysis;
        entry.intermediate = intermediate;
        entry.complete_prefix = complete_prefix;
        entry.capped = capped;
        entry.completed = false;
        entry.replaced = authoritative_replace && complete_prefix;
        entry.stream_revision = incoming_rev;
        entry.stream_final = incoming_final.unwrap_or(false);
        entry.text = if complete_prefix {
            Arc::new(text)
        } else {
            Arc::default()
        };
        self.enforce_message_budget(id);
        capped
    }
    fn ingest_message_delta(&mut self, id: Option<&str>, delta: &str, rev: Option<u64>) -> bool {
        let Some(id) = Self::valid_message_id(id) else {
            return false;
        };
        if let Some(entry) = self.messages.iter_mut().find(|m| m.id == id) {
            if entry.analysis || !entry.complete_prefix || entry.capped || delta.is_empty() {
                return false;
            }
            if entry.text.len() + delta.len() <= STREAM_MESSAGE_MAX_BYTES {
                Arc::make_mut(&mut entry.text).push_str(delta);
                if let Some(next_rev) = rev
                    && entry.stream_revision.is_none_or(|cur| next_rev >= cur)
                {
                    entry.stream_revision = Some(next_rev);
                }
                self.enforce_message_budget(id);
                return false;
            }
            // Freeze BOTH the already-streamed prefix AND `entry.stream_revision` because
            // this delta's bytes were NOT applied to `entry.text`. A longer rev-9 checkpoint
            // must NEVER be overwritten by a frozen rev-8 prefix when a rev-10 delta arrives (B-8).
            entry.capped = true;
            entry.replaced = false;
            return true;
        }
        let complete_prefix = self.saw_turn_start && delta.len() <= STREAM_MESSAGE_MAX_BYTES;
        let capped = self.saw_turn_start && delta.len() > STREAM_MESSAGE_MAX_BYTES;
        let entry = self.upsert_message(id);
        entry.complete_prefix = complete_prefix;
        entry.capped = capped;
        if complete_prefix {
            entry.stream_revision = rev;
            entry.text = Arc::new(delta.to_owned());
        }
        self.enforce_message_budget(id);
        capped
    }
    fn ingest_message_complete(&mut self, item: &Value, fallback_id: Option<&str>) {
        let Some(id) = Self::valid_message_id(item["id"].as_str().or(fallback_id)) else {
            return;
        };
        let analysis = item["phase"] == "analysis";
        let intermediate = Self::message_intermediate(item);
        let truncated =
            item["truncated"].as_bool() == Some(true) || item["capped"].as_bool() == Some(true);
        let incoming_rev = item["streamRevision"].as_u64();
        let incoming_final = item["streamFinal"].as_bool();
        let text = Self::message_text(item);
        let entry = self.upsert_message(id);
        entry.analysis = analysis;
        entry.intermediate = intermediate;
        entry.completed = true;
        if analysis {
            entry.complete_prefix = false;
            entry.capped = false;
            entry.replaced = false;
            entry.text = Arc::default();
        } else if truncated {
            // A capped/truncated live item/completed must never shorten text already shown,
            // and MUST NOT advance `stream_revision` or `stream_final` past what `entry.text`
            // actually contains so a longer uncapped checkpoint/final record always wins (B-8).
            if !text.is_empty()
                && text.len() <= STREAM_MESSAGE_MAX_BYTES
                && text.len() > entry.text.len()
            {
                entry.text = Arc::new(text);
                entry.complete_prefix = true;
            }
            entry.capped = true;
            entry.replaced = false;
        } else if !text.is_empty() {
            if text.len() <= STREAM_MESSAGE_MAX_BYTES {
                if !entry.capped || text.len() >= entry.text.len() {
                    entry.text = Arc::new(text);
                    entry.complete_prefix = true;
                    entry.capped = false;
                    if let Some(rev) = incoming_rev {
                        entry.stream_revision =
                            Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
                    }
                    if let Some(fin) = incoming_final {
                        entry.stream_final |= fin;
                    }
                }
            } else {
                if entry.text.is_empty() {
                    entry.complete_prefix = false;
                }
                // Freeze version when oversized text is discarded (B-8).
                entry.capped = true;
                entry.replaced = false;
            }
        } else {
            if let Some(rev) = incoming_rev {
                entry.stream_revision = Some(entry.stream_revision.map_or(rev, |cur| cur.max(rev)));
            }
            if let Some(fin) = incoming_final {
                entry.stream_final |= fin;
            }
        }
        self.enforce_message_budget(id);
    }
    pub fn restore_failed_turn(&mut self, revision: u64, turn: &Value) {
        if self.turn_revision == revision
            && self.phase() == Activity::Idle
            && turn["status"] == "failed"
        {
            self.failed(
                error_details(&turn["error"]).unwrap_or_else(|| "agent turn failed".into()),
            );
            self.failure_item_id = turn["id"].as_str().and_then(crate::turn_error_item_id);
        }
    }
    pub fn question(&self) -> Option<QuestionPrompt> {
        self.questions
            .iter()
            .find(|q| q.prompt.blocking)
            .or(self.questions.first())
            .map(|q| q.prompt.clone())
    }
    pub fn approval(&self) -> Option<Approval> {
        self.approval.as_ref().map(|a| a.approval.clone())
    }
    pub fn phase(&self) -> Activity {
        if self.questions.iter().any(|q| q.prompt.blocking) || self.approval.is_some() {
            Activity::Waiting
        } else {
            self.activity
        }
    }
    pub fn has_protected_activity(&self) -> bool {
        self.approval.is_some()
            || !self.questions.is_empty()
            || matches!(
                self.phase(),
                Activity::Sending
                    | Activity::Thinking
                    | Activity::Tool
                    | Activity::Responding
                    | Activity::Waiting
            )
    }
    pub fn begin(&mut self) {
        if matches!(self.activity, Activity::Idle | Activity::Failed) {
            self.prune_for_new_turn();
            self.clear_live_tools();
            self.current_turn = self.current_turn.wrapping_add(1);
            self.active_turn_id = None;
            self.last_outcome = None;
        }
        self.turn_revision = self.turn_revision.wrapping_add(1);
        self.saw_turn_start = true;
        self.activity = Activity::Sending;
        self.error = None;
        self.failure_item_id = None;
        self.bump_stream();
    }
    pub fn accepted(&mut self) {
        if self.activity == Activity::Sending {
            self.activity = Activity::Thinking;
            self.bump_stream();
        }
    }
    pub fn failed(&mut self, details: String) {
        self.mark_all_completed();
        self.clear_live_tools();
        self.last_outcome = Some(TurnOutcome::Failed);
        self.active_turn_id = None;
        self.turn_revision = self.turn_revision.wrapping_add(1);
        self.activity = Activity::Failed;
        self.error = Some(details);
        self.failure_item_id = None;
        self.bump_history();
    }
    pub fn disconnected(&mut self) {
        self.questions.clear();
        self.approval = None;
        self.messages.clear();
        self.clear_live_tools();
        self.saw_turn_start = false;
        self.failed("chat connection closed".into());
    }
    /// Clears stale pending approval/question requests when the live transport
    /// closes in an `Idle` or `Failed` phase (for example, an unanswered
    /// non-blocking question) without manufacturing a bogus turn failure.
    pub fn clear_pending_interactions(&mut self) -> bool {
        if self.approval.is_none() && self.questions.is_empty() {
            return false;
        }
        self.approval = None;
        self.questions.clear();
        self.bump_stream();
        true
    }
    pub fn ingest(&mut self, value: &Value, thread: &str) {
        let Some(method) = value["method"].as_str() else {
            return;
        };
        let p = &value["params"];
        if method == "serverRequest/resolved" {
            if p.get("threadId").is_some() && p["threadId"] != thread {
                return;
            }
            self.questions
                .retain(|q| q.raw_id.as_ref() != Some(&p["requestId"]));
            if self
                .approval
                .as_ref()
                .is_some_and(|a| a.raw_id == p["requestId"])
            {
                self.approval = None;
            }
            self.bump_stream();
            return;
        }
        if p["threadId"] != thread {
            return;
        }
        if matches!(method, "item/started" | "item/completed")
            && let Some(pending) = crate::async_input::from_item(
                thread,
                p["turnId"].as_str().unwrap_or_default(),
                &p["item"],
            )
        {
            self.reconcile_async(&crate::async_input::History {
                pending: vec![pending],
                answered: vec![],
            });
            self.bump_history();
            return;
        }
        match method {
            "item/tool/requestUserInput" if value.get("id").is_some() => {
                let Ok(questions) = serde_json::from_value::<Vec<Question>>(p["questions"].clone())
                else {
                    return;
                };
                if questions.is_empty()
                    || questions.len() > 12
                    || questions.iter().any(|q| q.id.is_empty())
                {
                    return;
                }
                let identity = json!({"thread":p["threadId"],"turn":p["turnId"],"item":p["itemId"],"questions":p["questions"]});
                let id = format!("question-{}", fingerprint(&identity.to_string()));
                let pending = PendingQuestion {
                    raw_id: Some(value["id"].clone()),
                    turn: p["turnId"].as_str().unwrap_or_default().into(),
                    prompt: QuestionPrompt {
                        id: id.clone(),
                        questions,
                        blocking: p["isBlocking"].as_bool().unwrap_or(true),
                    },
                };
                if let Some(previous) = self.questions.iter_mut().find(|q| q.prompt.id == id) {
                    *previous = pending;
                } else if self.questions.len() < 8 {
                    self.questions.push(pending);
                }
                self.bump_stream();
            }
            "item/commandExecution/requestApproval" | "item/fileChange/requestApproval"
                if value.get("id").is_some() =>
            {
                let offered = p["availableDecisions"].as_array();
                let decisions: Vec<_> = ["accept", "decline"]
                    .into_iter()
                    .filter(|d| offered.is_none_or(|a| a.contains(&json!(d))))
                    .map(|d| json!(d))
                    .collect();
                if decisions.is_empty() {
                    return;
                }
                let prompt = [
                    p["reason"].as_str(),
                    p["command"].as_str(),
                    p["cwd"].as_str(),
                    p["grantRoot"].as_str(),
                    p["toolName"].as_str(),
                ]
                .into_iter()
                .flatten()
                .collect::<Vec<_>>()
                .join("\n");
                // File-change requests lacking a concrete description stay in the terminal.
                if prompt.trim().is_empty() {
                    return;
                }
                self.approval = Some(PendingApproval {
                    raw_id: value["id"].clone(),
                    turn: p["turnId"].as_str().unwrap_or_default().into(),
                    approval: Approval {
                        id: format!("rpc-{}", fingerprint(&value.to_string())),
                        prompt,
                        explanation: p["reason"].as_str().map(str::to_owned),
                        command: p["command"].as_str().map(str::to_owned),
                        working_directory: p["cwd"].as_str().map(str::to_owned),
                        operation: p["toolName"]
                            .as_str()
                            .map(str::to_owned)
                            .or_else(|| p["command"].as_str().map(|_| "bash".into())),
                        details: p["toolInput"]
                            .as_object()
                            .into_iter()
                            .flatten()
                            .filter(|(key, _)| {
                                !matches!(key.as_str(), "command" | "cwd" | "justification")
                            })
                            .map(|(name, value)| crate::ApprovalDetail {
                                name: name.clone(),
                                value: value.as_str().map(str::to_owned).unwrap_or_else(|| {
                                    serde_json::to_string_pretty(value).unwrap_or_default()
                                }),
                            })
                            .collect(),
                        choices: decisions
                            .iter()
                            .map(|d| Choice {
                                label: if d == "accept" { "Yes" } else { "No" }.into(),
                                keys: vec![],
                            })
                            .collect(),
                    },
                    decisions,
                });
                self.bump_stream();
            }
            "turn/started" => {
                let turn_id = p["turn"]["id"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                let same_open_turn = self.last_outcome.is_none()
                    && ((self.active_turn_id.is_none()
                        && !self.messages.iter().any(|m| m.turn == self.current_turn))
                        || (turn_id.is_some() && self.active_turn_id == turn_id));
                if !same_open_turn {
                    self.prune_for_new_turn();
                    self.clear_live_tools();
                    self.current_turn = self.current_turn.wrapping_add(1);
                    self.last_outcome = None;
                }
                if turn_id.is_some() {
                    self.active_turn_id = turn_id;
                }
                self.turn_revision = self.turn_revision.wrapping_add(1);
                self.saw_turn_start = true;
                self.activity = Activity::Thinking;
                self.error = None;
                self.failure_item_id = None;
                self.bump_stream();
            }
            "turn/intent" => {
                if let Some(intent) = p["text"]
                    .as_str()
                    .and_then(crate::tool_activity::finalize_turn_intent)
                {
                    self.turn_intent = Some(intent);
                    self.bump_stream();
                }
            }
            "turn/completed" => {
                self.mark_all_completed();
                self.clear_live_tools();
                self.turn_revision = self.turn_revision.wrapping_add(1);
                let turn = p["turn"]["id"].as_str().unwrap_or_default();
                let status = p["turn"]["status"].as_str();
                self.last_outcome = Some(match status {
                    Some("failed") => TurnOutcome::Failed,
                    Some("interrupted") => TurnOutcome::Interrupted,
                    _ => TurnOutcome::Completed,
                });
                self.active_turn_id = None;
                let terminal_failure = matches!(status, Some("failed" | "interrupted"));
                self.questions.retain(|q| {
                    q.raw_id.is_none()
                        || q.turn != turn
                        || (!q.prompt.blocking && !terminal_failure)
                });
                if self.approval.as_ref().is_some_and(|a| a.turn == turn) {
                    self.approval = None;
                }
                self.activity = if status == Some("failed") {
                    Activity::Failed
                } else {
                    Activity::Idle
                };
                self.error = error_details(&p["turn"]["error"]);
                self.failure_item_id = if self.activity == Activity::Failed {
                    crate::turn_error_item_id(turn)
                } else {
                    None
                };
                self.bump_history();
            }
            "item/started" => match p["item"]["type"].as_str() {
                Some("reasoning") => {
                    self.activity = Activity::Thinking;
                    self.bump_stream();
                }
                Some(
                    "commandExecution"
                    | "fileChange"
                    | "mcpToolCall"
                    | "dynamicToolCall"
                    | "customToolCall"
                    | "webSearch"
                    | "imageView"
                    | "imageGeneration"
                    | "collabAgentToolCall",
                ) => {
                    self.activity = Activity::Tool;
                    self.ingest_tool_live(&p["item"], true);
                    self.bump_history();
                }
                Some("agentMessage") => {
                    self.activity = if p["item"]["phase"] == "analysis" {
                        Activity::Thinking
                    } else {
                        Activity::Responding
                    };
                    if self.ingest_message_start(&p["item"]) {
                        self.bump_history();
                    } else {
                        self.bump_stream();
                    }
                }
                _ => {}
            },
            "item/updated" => {
                if p["item"]["type"] == "agentMessage" {
                    if self.ingest_message_start(&p["item"]) {
                        self.bump_history();
                    } else {
                        self.bump_stream();
                    }
                } else if self.ingest_tool_live(&p["item"], true) {
                    if !matches!(self.activity, Activity::Waiting | Activity::Failed) {
                        self.activity = Activity::Tool;
                    }
                    self.bump_stream();
                }
            }
            "item/agentMessage/delta" => {
                let id = p["itemId"].as_str().or_else(|| p["item"]["id"].as_str());
                let analysis =
                    id.is_some_and(|id| self.messages.iter().any(|m| m.id == id && m.analysis));
                if !analysis {
                    self.activity = Activity::Responding;
                    if self.ingest_message_delta(
                        id,
                        p["delta"].as_str().unwrap_or_default(),
                        p["streamRevision"].as_u64(),
                    ) {
                        self.bump_history();
                    } else {
                        self.bump_stream();
                    }
                }
            }
            "item/completed" => {
                if p["item"]["type"] == "agentMessage" {
                    self.ingest_message_complete(&p["item"], p["itemId"].as_str());
                } else {
                    self.ingest_tool_live(&p["item"], false);
                }
                self.bump_history();
            }
            "thread/status/changed" => {
                if p["status"]["type"] == "idle" || p["status"]["type"] == "notLoaded" {
                    self.mark_all_completed();
                    self.clear_live_tools();
                    if self.activity != Activity::Failed {
                        self.activity = Activity::Idle;
                    }
                    self.bump_history();
                } else if p["status"]["type"] == "active" && self.activity == Activity::Idle {
                    self.activity = Activity::Thinking;
                    self.bump_stream();
                }
            }
            "error" if p["willRetry"] != true => {
                self.failed(
                    error_details(&p["error"]).unwrap_or_else(|| "agent turn failed".into()),
                );
                self.failure_item_id = p["turnId"].as_str().and_then(crate::turn_error_item_id);
            }
            _ if value.get("id").is_some() => {
                self.activity = Activity::Waiting;
                self.bump_stream();
            }
            _ => {}
        }
    }
    pub fn question_reply(&self, id: &str, answers: &[Answer]) -> Result<Value, Error> {
        let pending = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id)
            .ok_or(Error::Invalid("question expired"))?;
        let raw_id = pending
            .raw_id
            .as_ref()
            .ok_or(Error::Invalid("asynchronous question requires a follow-up"))?;
        let values = Self::answer_values(pending, answers)?;
        Ok(json!({"id":raw_id,"result":{"answers":values}}))
    }

    /// A new user message may leave a blocking form unanswered. This is the
    /// provider's empty response, never a made-up choice or an approval reply.
    pub fn unanswered_question_replies(&self) -> Vec<(String, Value)> {
        self.questions
            .iter()
            .filter(|q| q.prompt.blocking)
            .filter_map(|pending| {
                let raw_id = pending.raw_id.as_ref()?;
                Some((
                    pending.prompt.id.clone(),
                    json!({"id":raw_id,"result":{"answers":{}}}),
                ))
            })
            .collect()
    }

    pub fn async_reply(&self, id: &str, answers: &[Answer]) -> Result<Option<String>, Error> {
        let pending = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id)
            .ok_or(Error::Invalid("question expired"))?;
        if pending.raw_id.is_some() {
            return Ok(None);
        }
        let values = Self::answer_values(pending, answers)?;
        let replies: Vec<_> = pending
            .prompt
            .questions
            .iter()
            .map(|question| {
                json!({
                    "questionItemId":question.id, "question":question.question,
                    "answer":values[&question.id]["answers"][0],
                })
            })
            .collect();
        Ok(Some(format!(
            "<send_user_message_question_reply>\n{}\n</send_user_message_question_reply>",
            serde_json::to_string(&replies)?
        )))
    }

    pub fn reconcile_async(&mut self, history: &crate::async_input::History) {
        let before: Vec<(String, usize)> = self
            .questions
            .iter()
            .map(|q| (q.prompt.id.clone(), q.prompt.questions.len()))
            .collect();
        for id in &history.answered {
            if !self.answered_async.contains(id) {
                self.answered_async.push(id.clone());
            }
        }
        if self.answered_async.len() > 2048 {
            self.answered_async
                .drain(..self.answered_async.len() - 2048);
        }
        for q in self.questions.iter_mut().filter(|q| q.raw_id.is_none()) {
            q.prompt
                .questions
                .retain(|f| !self.answered_async.contains(&f.id));
        }
        self.questions.retain(|q| !q.prompt.questions.is_empty());
        for source in &history.pending {
            let mut prompt = source.prompt.clone();
            prompt
                .questions
                .retain(|f| !self.answered_async.contains(&f.id));
            if prompt.questions.is_empty() {
                continue;
            }
            let pending = PendingQuestion {
                raw_id: None,
                turn: source.turn.clone(),
                prompt,
            };
            if let Some(previous) = self
                .questions
                .iter_mut()
                .find(|q| q.prompt.id == pending.prompt.id)
            {
                *previous = pending;
            } else if self.questions.len() < 8 {
                self.questions.push(pending);
            }
        }
        let after: Vec<(String, usize)> = self
            .questions
            .iter()
            .map(|q| (q.prompt.id.clone(), q.prompt.questions.len()))
            .collect();
        if before != after {
            self.bump_stream();
        }
    }

    fn answer_values(
        pending: &PendingQuestion,
        answers: &[Answer],
    ) -> Result<serde_json::Map<String, Value>, Error> {
        if answers.len() != pending.prompt.questions.len() {
            return Err(Error::Invalid("answer every question"));
        }
        let mut values = serde_json::Map::new();
        for question in &pending.prompt.questions {
            let matching: Vec<_> = answers
                .iter()
                .filter(|a| a.question_id == question.id)
                .collect();
            if matching.len() != 1 {
                return Err(Error::Invalid("question answer mismatch"));
            }
            let answer = if question.is_secret {
                matching[0].value.as_str()
            } else {
                matching[0].value.trim()
            };
            if answer.is_empty() || answer.len() > 16384 {
                return Err(Error::Invalid("answer length"));
            }
            if !question.is_other
                && question.options.as_ref().is_some_and(|options| {
                    if options.is_empty() {
                        return false;
                    }
                    if question.is_multi_select {
                        let selected: Vec<_> = answer
                            .split('\n')
                            .map(str::trim)
                            .filter(|part| !part.is_empty())
                            .collect();
                        selected.is_empty()
                            || selected
                                .iter()
                                .any(|part| !options.iter().any(|o| o.label == *part))
                    } else {
                        !options.iter().any(|o| o.label == answer)
                    }
                })
            {
                return Err(Error::Invalid("answer must be an offered option"));
            }
            values.insert(question.id.clone(), json!({"answers":[answer]}));
        }
        Ok(values)
    }
    pub fn approval_reply(&self, id: &str, choice: u32) -> Result<Value, Error> {
        let pending = self
            .approval
            .as_ref()
            .filter(|a| a.approval.id == id)
            .ok_or(Error::Invalid("approval expired"))?;
        let decision = pending
            .decisions
            .get(choice as usize)
            .ok_or(Error::Invalid("approval choice"))?;
        Ok(json!({"id":pending.raw_id,"result":{"decision":decision}}))
    }
    pub fn answered(&mut self, id: &str) {
        if let Some(pending) = self
            .questions
            .iter()
            .find(|q| q.prompt.id == id && q.raw_id.is_none())
        {
            for field in &pending.prompt.questions {
                if !self.answered_async.contains(&field.id) {
                    self.answered_async.push(field.id.clone());
                }
            }
        }
        self.questions.retain(|q| q.prompt.id != id);
        if self.approval.as_ref().is_some_and(|a| a.approval.id == id) {
            self.approval = None;
        }
        if !matches!(self.activity, Activity::Idle | Activity::Failed) {
            self.activity = Activity::Thinking;
        }
        self.bump_stream();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn request() -> Value {
        json!({"id":7,"method":"item/tool/requestUserInput","params":{"threadId":"t","turnId":"turn","isBlocking":true,"questions":[{"id":"colour","header":"Colour","question":"Which colour?","isOther":true,"options":[{"label":"Blue","description":"Blue"},{"label":"Green","description":"Green"}]}]}})
    }
    #[test]
    fn continuing_without_answers_resolves_only_blocking_question_rpcs() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "t");
        let mut another = request();
        another["id"] = json!("another-request");
        another["params"]["itemId"] = json!("another-item");
        state.ingest(&another, "t");
        state.ingest(&json!({"id":9,"method":"item/commandExecution/requestApproval","params":{"threadId":"t","turnId":"turn","command":"owned-fixture"}}), "t");
        let replies = state.unanswered_question_replies();
        assert_eq!(replies.len(), 2);
        assert_eq!(replies[0].1, json!({"id":7,"result":{"answers":{}}}));
        assert_eq!(
            replies[1].1,
            json!({"id":"another-request","result":{"answers":{}}})
        );
        // Preparing a continuation cannot discard the form before transport succeeds.
        assert!(state.question().is_some());
        for (id, _) in replies {
            state.answered(&id);
        }
        assert!(state.question().is_none());
        assert!(state.approval().is_some());
        assert_eq!(state.phase(), Activity::Waiting);
        assert!(state.unanswered_question_replies().is_empty());
    }

    #[test]
    fn continuation_never_answers_nonblocking_expired_or_other_thread_questions() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "other-thread");
        assert!(state.unanswered_question_replies().is_empty());
        let mut nonblocking = request();
        nonblocking["params"]["isBlocking"] = json!(false);
        state.ingest(&nonblocking, "t");
        assert!(state.question().is_some());
        assert!(state.unanswered_question_replies().is_empty());
        state.ingest(
            &json!({"method":"serverRequest/resolved","params":{"threadId":"t","requestId":7}}),
            "t",
        );
        assert!(state.question().is_none());
        assert!(state.unanswered_question_replies().is_empty());
    }
    #[test]
    fn submitted_display_records_preserve_question_order_and_mask_secrets() {
        let prompt = QuestionPrompt {
            id: "p".into(),
            blocking: true,
            questions: vec![
                Question {
                    id: "a".into(),
                    header: "Short".into(),
                    question: "Full first question?".into(),
                    is_other: true,
                    is_secret: false,
                    is_multi_select: false,
                    options: None,
                },
                Question {
                    id: "b".into(),
                    header: "Secret".into(),
                    question: "Enter secret".into(),
                    is_other: true,
                    is_secret: true,
                    is_multi_select: false,
                    options: None,
                },
            ],
        };
        let records = prompt.reply_records(&[
            Answer {
                question_id: "b".into(),
                value: "sensitive".into(),
            },
            Answer {
                question_id: "a".into(),
                value: "  A long answer\nwith another line  ".into(),
            },
        ]);
        assert_eq!(records[0].question, "Full first question?");
        assert_eq!(records[0].answer, "A long answer\nwith another line");
        assert_eq!(records[1].answer, "••••");
    }
    #[test]
    fn unknown_server_requests_stop_the_processing_indicator_without_inventing_options() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        state.ingest(&json!({"id":99,"method":"mcpServer/elicitation/request","params":{"threadId":"t","message":"External interaction"}}),"t");
        assert_eq!(state.phase(), Activity::Waiting);
        assert!(state.question().is_none());
        assert!(state.approval().is_none());
    }
    #[test]
    fn model_questions_accept_choices_or_free_text_and_expire_on_resolution() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "t");
        let prompt = state.question().unwrap();
        assert_eq!(state.phase(), Activity::Waiting);
        let reply = state
            .question_reply(
                &prompt.id,
                &[Answer {
                    question_id: "colour".into(),
                    value: "Custom colour".into(),
                }],
            )
            .unwrap();
        assert_eq!(
            reply["result"]["answers"]["colour"]["answers"][0],
            "Custom colour"
        );
        assert_eq!(reply["id"], 7);
        state.ingest(
            &json!({"method":"serverRequest/resolved","params":{"requestId":7}}),
            "t",
        );
        assert!(state.question().is_none());
        assert!(
            state
                .question_reply(
                    &prompt.id,
                    &[Answer {
                        question_id: "colour".into(),
                        value: "Blue".into()
                    }]
                )
                .is_err()
        );
    }
    #[test]
    fn requests_and_answers_cannot_cross_threads_or_question_ids() {
        let mut state = RuntimeState::default();
        state.ingest(&request(), "other");
        assert!(state.question().is_none());
        state.ingest(&request(), "t");
        let id = state.question().unwrap().id;
        assert!(state.question_reply(&id, &[]).is_err());
        assert!(
            state
                .question_reply(
                    &id,
                    &[Answer {
                        question_id: "wrong".into(),
                        value: "Blue".into()
                    }]
                )
                .is_err()
        );
    }
    #[test]
    fn thinking_stops_on_completion_failure_and_waiting() {
        let mut state = RuntimeState::default();
        state.begin();
        assert_eq!(state.phase(), Activity::Sending);
        state.accepted();
        assert_eq!(state.phase(), Activity::Thinking);
        state.ingest(&request(), "t");
        assert_eq!(state.phase(), Activity::Waiting);
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn","status":"completed"}}}),"t");
        assert_eq!(state.phase(), Activity::Idle);
        assert!(state.question().is_none());
        state.failed("offline".into());
        assert_eq!(state.phase(), Activity::Failed);
    }
    #[test]
    fn restricted_approval_never_exposes_an_unoffered_accept() {
        let mut state = RuntimeState::default();
        state.ingest(&json!({"id":8,"method":"item/commandExecution/requestApproval","params":{"threadId":"t","turnId":"turn","command":"python3 task.py","availableDecisions":["decline","cancel"]}}),"t");
        let approval = state.approval().unwrap();
        assert_eq!(approval.choices.len(), 1);
        assert_eq!(approval.choices[0].label, "No");
        assert_eq!(
            state.approval_reply(&approval.id, 0).unwrap()["result"]["decision"],
            "decline"
        );
    }

    #[test]
    fn replayed_question_keeps_its_form_identity_and_nonblocking_questions_remain_answerable() {
        let mut value = request();
        value["params"]["isBlocking"] = json!(false);
        let mut state = RuntimeState::default();
        state.ingest(&value, "t");
        let id = state.question().unwrap().id;
        value["id"] = json!(99);
        state.ingest(&value, "t");
        assert_eq!(state.question().unwrap().id, id);
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn","status":"completed"}}}),"t");
        assert_eq!(state.phase(), Activity::Idle);
        let reply = state
            .question_reply(
                &id,
                &[Answer {
                    question_id: "colour".into(),
                    value: "Blue".into(),
                }],
            )
            .unwrap();
        assert_eq!(reply["id"], 99);
    }

    #[test]
    fn terminal_model_error_remains_visible_until_the_next_turn() {
        let mut state = RuntimeState::default();
        state.ingest(&json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"failed","status":"failed","error":{"message":"Selected model is at capacity. Please try a different model.","codexErrorInfo":"serverOverloaded"}}}}), "t");
        state.ingest(&json!({"method":"thread/status/changed","params":{"threadId":"t","status":{"type":"idle"}}}), "t");
        assert_eq!(state.phase(), Activity::Failed);
        assert!(state.error.as_ref().unwrap().contains("serverOverloaded"));
        assert!(state.error.as_ref().unwrap().contains("at capacity"));
        let history = crate::parse_history("codex", br#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"failed","error":{"message":"Selected model is at capacity. Please try a different model.","codex_error_info":"server_overloaded"}}}"#);
        assert_eq!(state.failure_item_id(), Some(history[0].id.as_str()));
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"next"}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Thinking);
        assert!(state.error.is_none());
        assert!(state.failure_item_id().is_none());
    }

    #[test]
    fn reconnect_restores_the_last_terminal_failure() {
        let mut state = RuntimeState::default();
        let revision = state.turn_revision();
        state.restore_failed_turn(revision, &json!({"id":"saved","status":"failed","error":{"message":"provider unavailable","codexErrorInfo":"serverOverloaded"}}));
        assert_eq!(state.phase(), Activity::Failed);
        assert_eq!(state.failure_item_id(), Some("turn-error-saved"));
        assert_eq!(
            state.error.as_deref(),
            Some("serverOverloaded: provider unavailable")
        );
    }

    #[test]
    fn late_failure_lookup_cannot_replace_a_new_turn() {
        let mut state = RuntimeState::default();
        let revision = state.turn_revision();
        state.begin();
        state.accepted();
        state.restore_failed_turn(
            revision,
            &json!({"status":"failed","error":{"message":"old failure"}}),
        );
        assert_eq!(state.phase(), Activity::Thinking);
        assert!(state.error.is_none());
    }

    #[test]
    fn streamed_agent_messages_accumulate_deltas_exclude_analysis_and_wake_history() {
        let mut state = RuntimeState::default();
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","turnId":"turn-1","item":{"id":"private","type":"agentMessage","phase":"analysis"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"private","delta":"secret"}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Thinking);
        assert!(state.streamed_messages().is_empty());

        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","turnId":"turn-1","item":{"id":"msg-1","type":"agentMessage","phase":"commentary"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"msg-1","delta":"Checking "}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"msg-1","delta":"X11."}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Responding);
        assert_eq!(
            state.streamed_messages(),
            vec![StreamedMessage {
                id: "msg-1".into(),
                text: "Checking X11.".into(),
                intermediate: true,
                turn: 0,
                active: true,
                ..StreamedMessage::default()
            }]
        );
        let history_before = state.history_revision();
        state.ingest(
            &json!({"method":"item/completed","params":{"threadId":"t","turnId":"turn-1","item":{"id":"msg-1","type":"agentMessage","phase":"commentary","text":"Checking X11."}}}),
            "t",
        );
        assert!(state.history_revision() > history_before);
        assert!(!state.streamed_messages()[0].active);

        let tool_history_before = state.history_revision();
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","turnId":"turn-1","item":{"id":"call-1","type":"commandExecution"}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Tool);
        assert!(state.history_revision() > tool_history_before);

        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","turnId":"turn-1","item":{"id":"msg-2","type":"agentMessage","phase":"final_answer"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"msg-2","delta":"Full answer"}}),
            "t",
        );
        let history_before_complete = state.history_revision();
        state.ingest(
            &json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn-1","status":"completed"}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Idle);
        assert!(state.history_revision() > history_before_complete);
        let streamed = state.streamed_messages();
        assert_eq!(streamed.len(), 2);
        assert_eq!(streamed[1].text, "Full answer");
        assert!(!streamed[1].intermediate);
        assert!(!streamed[1].active);
    }

    #[test]
    fn mid_turn_attach_hides_partial_suffix_until_item_completion_provides_full_text() {
        let mut state = RuntimeState::default();
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"msg-mid","delta":"tail without prefix"}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Responding);
        assert!(state.streamed_messages().is_empty());
        state.ingest(
            &json!({"method":"item/completed","params":{"threadId":"t","item":{"id":"msg-mid","type":"agentMessage","phase":"final_answer","text":"prefix and tail without prefix"}}}),
            "t",
        );
        assert_eq!(
            state.streamed_messages(),
            vec![StreamedMessage {
                id: "msg-mid".into(),
                text: "prefix and tail without prefix".into(),
                intermediate: false,
                turn: 0,
                active: false,
                ..StreamedMessage::default()
            }]
        );
        // Subsequent messages started after joining mid-turn stream live immediately.
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","item":{"id":"msg-next","type":"agentMessage","phase":"final_answer"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"msg-next","delta":"live next"}}),
            "t",
        );
        assert_eq!(state.streamed_messages().len(), 2);
        assert_eq!(state.streamed_messages()[1].text, "live next");
        assert!(state.streamed_messages()[1].active);
    }

    #[test]
    fn empty_first_delta_and_duplicate_item_started_preserve_streaming_prefix() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"m-1","delta":""}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"m-1","delta":"Hello"}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","item":{"id":"m-1","type":"agentMessage","text":""}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"m-1","delta":" world"}}),
            "t",
        );
        assert_eq!(state.streamed_messages().len(), 1);
        assert_eq!(state.streamed_messages()[0].text, "Hello world");
    }

    #[test]
    fn interrupted_turn_clears_on_next_turn_while_mid_turn_steer_keeps_active_stream() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","item":{"id":"m-1","type":"agentMessage"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"m-1","delta":"working"}}),
            "t",
        );
        // Steering while active must not drop the live message.
        state.begin();
        state.accepted();
        assert_eq!(state.streamed_messages().len(), 1);
        assert_eq!(state.streamed_messages()[0].text, "working");

        state.ingest(
            &json!({"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn-1","status":"interrupted"}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Idle);
        assert_eq!(state.streamed_messages().len(), 1);
        assert!(!state.streamed_messages()[0].active);

        // Starting the next turn drops aborted/unpersisted prior-turn fragments.
        state.begin();
        assert!(state.streamed_messages().is_empty());
    }

    #[test]
    fn long_streamed_reply_freezes_prefix_at_cap_and_bounds_total_memory() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        let half = "a".repeat(300 * 1024);
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","item":{"id":"long-1","type":"agentMessage"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"long-1","delta":half}}),
            "t",
        );
        let history_before_cap = state.history_revision();
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"long-1","delta":half}}),
            "t",
        );
        assert!(state.history_revision() > history_before_cap);
        assert_eq!(state.streamed_messages().len(), 1);
        assert_eq!(state.streamed_messages()[0].text.len(), 300 * 1024);

        // Multiple large messages stay within STREAM_TOTAL_MAX_BYTES while protecting the newest.
        for i in 0..8 {
            let id = format!("big-{i}");
            let body = "b".repeat(400 * 1024);
            state.ingest(
                &json!({"method":"item/started","params":{"threadId":"t","item":{"id":id,"type":"agentMessage"}}}),
                "t",
            );
            state.ingest(
                &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":id,"delta":body}}),
                "t",
            );
        }
        let total: usize = state.streamed_messages().iter().map(|m| m.text.len()).sum();
        assert!(total <= STREAM_TOTAL_MAX_BYTES);
        assert_eq!(state.streamed_messages().last().unwrap().id, "big-7");
    }

    #[test]
    fn shorter_authoritative_replace_updates_stream_and_keeps_truncation_guard() {
        let mut state = RuntimeState::default();
        state.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t1", "turn": { "id": "turn-1" } }
            }),
            "t1",
        );
        state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t1", "item": { "id": "m1", "type": "agentMessage", "text": "" } }
            }),
            "t1",
        );
        state.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t1", "itemId": "m1", "delta": "first" }
            }),
            "t1",
        );
        assert_eq!(state.streamed_messages()[0].text, "first");

        // Ordinary (non-replace) shorter item/started must NOT shorten already-streamed text.
        state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t1", "item": { "id": "m1", "type": "agentMessage", "text": "ab" } }
            }),
            "t1",
        );
        assert_eq!(state.streamed_messages()[0].text, "first");

        // Authoritative replace=true DOES shorten text: "first" -> "FIX", then delta "!" -> "FIX!".
        state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t1", "item": { "id": "m1", "type": "agentMessage", "text": "FIX", "replace": true } }
            }),
            "t1",
        );
        assert_eq!(state.streamed_messages()[0].text, "FIX");
        assert!(state.streamed_messages()[0].replaced);
        state.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t1", "itemId": "m1", "delta": "!" }
            }),
            "t1",
        );
        assert_eq!(state.streamed_messages()[0].text, "FIX!");

        // Truncation guard remains enforced even when replace=true is accompanied by capped=true.
        state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t1", "item": { "id": "m1", "type": "agentMessage", "text": "x", "replace": true, "capped": true } }
            }),
            "t1",
        );
        assert_eq!(state.streamed_messages()[0].text, "FIX!");
        assert!(
            state.streamed_messages()[0].capped && !state.streamed_messages()[0].replaced,
            "capped must immediately clear replaced flag (B-8)"
        );

        // B-8 Round 5/7: replace=true with explicit streamRevision followed by growth past
        // 512 KiB sets capped, clears replaced, and preserves the strictly higher streamRevision
        // so dominance is decided purely by (final, revision).
        let mut cap_state = RuntimeState::default();
        cap_state.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t2", "turn": { "id": "turn-2" } }
            }),
            "t2",
        );
        cap_state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t2", "item": { "id": "m2", "type": "agentMessage", "text": "FIX", "replace": true, "streamRevision": 2, "streamFinal": false } }
            }),
            "t2",
        );
        assert!(cap_state.streamed_messages()[0].replaced);
        assert_eq!(cap_state.streamed_messages()[0].stream_revision, Some(2));
        cap_state.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t2", "itemId": "m2", "streamRevision": 3, "delta": "a".repeat(STREAM_MESSAGE_MAX_BYTES - 3) }
            }),
            "t2",
        );
        assert_eq!(
            cap_state.streamed_messages()[0].text.len(),
            STREAM_MESSAGE_MAX_BYTES
        );
        assert_eq!(cap_state.streamed_messages()[0].stream_revision, Some(3));
        cap_state.ingest(
            &serde_json::json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t2", "itemId": "m2", "streamRevision": 4, "delta": "!" }
            }),
            "t2",
        );
        assert_eq!(
            cap_state.streamed_messages()[0].text.len(),
            STREAM_MESSAGE_MAX_BYTES
        );
        assert!(
            cap_state.streamed_messages()[0].capped
                && !cap_state.streamed_messages()[0].replaced
                && cap_state.streamed_messages()[0].stream_revision == Some(3),
            "overflowing STREAM_MESSAGE_MAX_BYTES must freeze stream_revision at the last stored text, set capped, and clear replaced (B-8)"
        );
        // A truncated item/completed carrying rev=10 and streamFinal=true must ALSO keep
        // the frozen rev=3 / non-final version so a longer uncapped checkpoint wins (B-8).
        cap_state.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t2", "item": { "id": "m2", "type": "agentMessage", "text": "short preview", "truncated": true, "streamRevision": 10, "streamFinal": true } }
            }),
            "t2",
        );
        assert_eq!(
            cap_state.streamed_messages()[0].text.len(),
            STREAM_MESSAGE_MAX_BYTES
        );
        assert_eq!(cap_state.streamed_messages()[0].stream_revision, Some(3));
        assert!(!cap_state.streamed_messages()[0].stream_final);

        // B-8 Round 9: 9 x 60,000 'a' (frozen at 480,000 B rev=8) -> truncated completed expands
        // preview to 524,288 B (still rev=8, final=false, capped=true) -> late 480,000 B rev=8
        // non-final checkpoint MUST NOT shrink 524,288 B back to 480,000 B; final record wins.
        let mut r9_state = RuntimeState::default();
        r9_state.ingest(
            &serde_json::json!({
                "method": "turn/started",
                "params": { "threadId": "t9", "turn": { "id": "turn-9" } }
            }),
            "t9",
        );
        for rev in 1..=9u64 {
            r9_state.ingest(
                &serde_json::json!({
                    "method": "item/agentMessage/delta",
                    "params": { "threadId": "t9", "itemId": "m9", "streamRevision": rev, "delta": "a".repeat(60_000) }
                }),
                "t9",
            );
        }
        r9_state.ingest(
            &serde_json::json!({
                "method": "item/completed",
                "params": { "threadId": "t9", "item": { "id": "m9", "type": "agentMessage", "text": "a".repeat(STREAM_MESSAGE_MAX_BYTES), "truncated": true, "streamRevision": 10, "streamFinal": true } }
            }),
            "t9",
        );
        let r9_live = &r9_state.streamed_messages()[0];
        assert_eq!(r9_live.text.len(), STREAM_MESSAGE_MAX_BYTES);
        assert_eq!(r9_live.stream_revision, Some(8));
        assert!(!r9_live.stream_final);
        assert!(r9_live.capped);
        let mut late_cp = crate::Item::new(
            "m9".into(),
            crate::Role::Assistant,
            vec![crate::Block::Text("a".repeat(480_000))],
        );
        late_cp.stream_revision = Some(8);
        late_cp.stream_final = Some(false);
        assert!(
            !persisted_dominates_live(&late_cp, r9_live),
            "late 480,000 B rev=8 checkpoint must NOT shrink 524,288 B capped preview (B-8)"
        );
        let mut equal_cp = late_cp.clone();
        equal_cp.blocks = vec![crate::Block::Text("a".repeat(STREAM_MESSAGE_MAX_BYTES))];
        assert!(persisted_dominates_live(&equal_cp, r9_live));
        let mut final_rec = late_cp;
        final_rec.blocks = vec![crate::Block::Text("FINAL".into())];
        final_rec.stream_revision = Some(10);
        final_rec.stream_final = Some(true);
        assert!(persisted_dominates_live(&final_rec, r9_live));

        // B-8 Round 14: equal (final=true, rev=2) tie where projected persisted record has
        // shorter text (3 B with 2 attachments) than flat live completion frame (33 B markdown)
        // MUST let persisted win; same for non-final projected tie carrying `stream_raw_bytes=33`.
        let live_final_md = StreamedMessage {
            id: "m14".into(),
            text: "A![x](https://example.com/p.png)B".into(),
            stream_revision: Some(2),
            stream_final: true,
            ..StreamedMessage::default()
        };
        let mut persisted_final_proj = crate::Item::new(
            "m14".into(),
            crate::Role::Assistant,
            vec![crate::Block::Text("AB".into())],
        );
        persisted_final_proj.stream_revision = Some(2);
        persisted_final_proj.stream_final = Some(true);
        assert!(
            persisted_dominates_live(&persisted_final_proj, &live_final_md),
            "equal (final=true, rev=2) projected persisted record must beat raw live completion frame (B-8)"
        );
        let live_cp_md = StreamedMessage {
            stream_final: false,
            ..live_final_md
        };
        let mut persisted_cp_proj = persisted_final_proj;
        persisted_cp_proj.stream_final = Some(false);
        persisted_cp_proj.stream_raw_bytes = Some(33);
        assert!(
            persisted_dominates_live(&persisted_cp_proj, &live_cp_md),
            "equal (final=false, rev=2) projected checkpoint with raw_bytes=33 must match 33 B live frame (B-8)"
        );

        // Fresh RuntimeState receiving thread/resume item/started { replace: true, streamRevision }
        // immediately carries both the replace flag and streamRevision.
        let mut resume_state = RuntimeState::default();
        resume_state.ingest(
            &serde_json::json!({
                "method": "item/started",
                "params": { "threadId": "t3", "item": { "id": "m3", "type": "agentMessage", "text": "FIX", "replace": true, "streamRevision": 7, "streamFinal": false } }
            }),
            "t3",
        );
        assert!(resume_state.streamed_messages()[0].replaced);
        assert_eq!(resume_state.streamed_messages()[0].stream_revision, Some(7));
        assert!(!resume_state.streamed_messages()[0].stream_final);
        assert_eq!(resume_state.streamed_messages()[0].text, "FIX");

        // B-4 Round 5: turn/intent uses fail-closed redaction (omits entire field on secret signal).
        let mut intent_state = RuntimeState::default();
        intent_state.ingest(
            &serde_json::json!({
                "method": "turn/intent",
                "params": { "threadId": "t4", "text": "检查：\"run　--password　synthetic\"" }
            }),
            "t4",
        );
        assert_eq!(intent_state.turn_intent(), None);
    }

    #[test]
    fn disconnect_clears_streamed_messages_and_wakes_history() {
        let mut state = RuntimeState::default();
        state.begin();
        state.accepted();
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","itemId":"m-1","delta":"partial"}}),
            "t",
        );
        let history_before = state.history_revision();
        state.disconnected();
        assert_eq!(state.phase(), Activity::Failed);
        assert!(state.streamed_messages().is_empty());
        assert!(state.history_revision() > history_before);
    }

    #[test]
    fn mid_stream_resume_replays_prefix_and_continues_streaming_deltas() {
        let mut state = RuntimeState::default();
        // A delta arriving before thread/resume is ignored until the full prefix arrives.
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"m-1","delta":"stale"}}),
            "t",
        );
        assert!(state.streamed_messages().is_empty());

        // Managed Owner thread/resume replays turn/started + item/started with the full prefix so far.
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}),
            "t",
        );
        state.ingest(
            &json!({"method":"item/started","params":{"threadId":"t","turnId":"turn-1","item":{"id":"m-1","type":"agentMessage","text":"Hello "}}}),
            "t",
        );
        assert_eq!(state.phase(), Activity::Responding);
        assert_eq!(state.streamed_messages().len(), 1);
        assert_eq!(state.streamed_messages()[0].text, "Hello ");
        assert!(state.streamed_messages()[0].active);

        // Subsequent deltas append cleanly and item/completed marks it done and wakes history.
        state.ingest(
            &json!({"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"turn-1","itemId":"m-1","delta":"world"}}),
            "t",
        );
        assert_eq!(state.streamed_messages()[0].text, "Hello world");

        let history_before = state.history_revision();
        state.ingest(
            &json!({"method":"item/completed","params":{"threadId":"t","turnId":"turn-1","item":{"id":"m-1","type":"agentMessage","text":"Hello world"}}}),
            "t",
        );
        assert!(!state.streamed_messages()[0].active);
        assert!(state.history_revision() > history_before);
    }

    #[test]
    fn live_tool_started_updated_completed_and_capped_resume_behave_safely() {
        let mut state = RuntimeState::default();
        state.ingest(
            &json!({"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}),
            "t",
        );
        // Live tool started -> active_tool populated immediately.
        state.ingest(
            &json!({
                "method": "item/started",
                "params": {
                    "threadId": "t",
                    "turnId": "turn-1",
                    "item": {
                        "id": "call-1",
                        "type": "commandExecution",
                        "name": "exec_command",
                        "arguments": "{\"cmd\":\"cargo test -p kite-app\"}"
                    }
                }
            }),
            "t",
        );
        assert_eq!(state.phase(), Activity::Tool);
        let live = state.active_tool().expect("live tool activity");
        assert_eq!(live.kind, crate::ActivityKind::Test);
        assert_eq!(live.target.as_deref(), Some("kite-app"));
        assert_eq!(live.phase, crate::ToolPhase::Running);

        // Live ACP tool refinement via item/updated updates active_tool.
        state.ingest(
            &json!({
                "method": "item/updated",
                "params": {
                    "threadId": "t",
                    "turnId": "turn-1",
                    "item": {
                        "id": "call-1",
                        "type": "commandExecution",
                        "name": "exec_command",
                        "title": "验证未读计数单源",
                        "arguments": "{\"cmd\":\"cargo test -p kite-app\"}"
                    }
                }
            }),
            "t",
        );
        let updated = state.active_tool().expect("updated live tool");
        assert_eq!(updated.intent.as_deref(), Some("验证未读计数单源"));

        // Completing the tool clears active_tool.
        state.ingest(
            &json!({
                "method": "item/completed",
                "params": {
                    "threadId": "t",
                    "turnId": "turn-1",
                    "item": { "id": "call-1", "type": "commandExecution", "status": "completed" }
                }
            }),
            "t",
        );
        assert!(state.active_tool().is_none());

        // Mid-stream capped resume (B-C7): emits item/started with capped=true, text="".
        // Subsequent deltas must NOT leak as a tail-only fragment!
        state.ingest(
            &json!({
                "method": "item/started",
                "params": {
                    "threadId": "t",
                    "turnId": "turn-1",
                    "item": { "id": "msg-big", "type": "agentMessage", "text": "", "capped": true }
                }
            }),
            "t",
        );
        state.ingest(
            &json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t", "turnId": "turn-1", "itemId": "msg-big", "delta": "tail-only" }
            }),
            "t",
        );
        assert!(state.streamed_messages().is_empty());

        // Truncated item/completed (B-C4) never shortens text already streamed!
        state.ingest(
            &json!({
                "method": "item/started",
                "params": { "threadId": "t", "turnId": "turn-1", "item": { "id": "msg-2", "type": "agentMessage" } }
            }),
            "t",
        );
        state.ingest(
            &json!({
                "method": "item/agentMessage/delta",
                "params": { "threadId": "t", "turnId": "turn-1", "itemId": "msg-2", "delta": "already streamed long prefix" }
            }),
            "t",
        );
        state.ingest(
            &json!({
                "method": "item/completed",
                "params": {
                    "threadId": "t",
                    "turnId": "turn-1",
                    "item": { "id": "msg-2", "type": "agentMessage", "text": "short", "truncated": true }
                }
            }),
            "t",
        );
        assert_eq!(state.streamed_messages().len(), 1);
        assert_eq!(
            state.streamed_messages()[0].text,
            "already streamed long prefix"
        );
    }
}
