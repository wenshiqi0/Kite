//! Provider conversation records and explicit terminal choices. No UI or FFI.
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub mod async_input;
pub mod composer;
pub mod history;
pub mod interaction;
pub mod notifications;
mod presentation;
pub mod process;
pub mod providers;
pub mod sessions;
mod skill_context;
pub mod subagents;
mod tool_activity;
pub mod usage;

pub use sessions::{normalize_manual_title, sanitize_provisional_title};
pub use skill_context::resolve_skill_labels;
pub use tool_activity::{
    ActivityKind, ToolActivity, ToolDetail, ToolPhase, derive_tool_activity, derive_turn_intent,
    format_activity_line, project_tool_activities,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Role {
    User,
    Assistant,
    Tool,
    Error,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Tool {
    pub name: String,
    pub arguments: String,
    pub output: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub locations: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arguments_file: Option<composer::Attachment>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_file: Option<composer::Attachment>,
    pub complete: bool,
    pub failed: bool,
    pub computer: bool,
}
/// A submitted answer keeps its originating question across history and reconnects.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuestionReply {
    pub id: String,
    pub question: String,
    pub answer: String,
}

/// Where an item or a snapshot of it was taken from.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ItemOrigin {
    pub conversation: String,
    pub item: String,
}

/// Another conversation's content inside this one (RFC 0027). A live reference
/// exists only in Kite's own records; only a snapshot may enter provider input.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Reference {
    Live {
        conversation: String,
        item: String,
    },
    Snapshot {
        origin: ItemOrigin,
        captured_ms: i64,
        blocks: Vec<Block>,
    },
}

#[allow(clippy::large_enum_variant)]
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Block {
    Text(String),
    /// Display names of the skills attached to this message by the user.
    SkillSelection {
        names: Vec<String>,
    },
    /// Read-only presentation of provider-injected skill instructions.
    SkillContext {
        name: String,
        path: String,
        content: String,
    },
    Attachment(composer::Attachment),
    Tool(Tool),
    QuestionReply(QuestionReply),
    Embed(Reference),
}
impl Block {
    fn payload_len(&self) -> usize {
        match self {
            Self::Text(text) => text.len(),
            Self::SkillSelection { names } => names.iter().map(String::len).sum(),
            Self::SkillContext {
                name,
                path,
                content,
            } => name.len() + path.len() + content.len(),
            Self::Attachment(file) => file.name.len() + file.path.len(),
            Self::Tool(tool) => tool.arguments.len() + tool.output.len(),
            Self::QuestionReply(reply) => reply.question.len() + reply.answer.len(),
            Self::Embed(Reference::Live { .. }) => 0,
            Self::Embed(Reference::Snapshot { blocks, .. }) => {
                blocks.iter().map(Self::payload_len).sum()
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SkillLabel {
    name: String,
    label: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "StoredItem")]
pub struct Item {
    pub id: String,
    pub role: Role,
    pub blocks: Vec<Block>,
    pub intermediate: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin: Option<ItemOrigin>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_fingerprint: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub skill_labels: Vec<SkillLabel>,
    /// Monotonic stream revision emitted by Owner (`_kite_stream_revision`) for versioned
    /// stale-checkpoint vs newer-record resolution (B-5/B-8).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_revision: Option<u64>,
    /// Explicit finality emitted by Owner (`_kite_stream_final`): `Some(false)` for
    /// mid-stream `kite_stream` checkpoints, `Some(true)` for final `response_item`s,
    /// and `None` for legacy/native records (defaulting to final when unversioned).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_final: Option<bool>,
    /// Exact UTF-8 byte length of the raw pre-projection checkpoint text (`_kite_stream_raw_bytes`)
    /// so multi-block attachment checkpoints verify an exact prefix without `rfind` heuristics (B-8).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_raw_bytes: Option<usize>,
    /// Lowercase hex SHA-256 of the raw pre-projection checkpoint text (`_kite_stream_raw_sha256`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_raw_sha256: Option<String>,
}
impl Item {
    pub fn new(id: String, role: Role, blocks: Vec<Block>) -> Self {
        Self {
            id,
            role,
            blocks,
            intermediate: false,
            origin: None,
            source_fingerprint: None,
            skill_labels: Vec::new(),
            stream_revision: None,
            stream_final: None,
            stream_raw_bytes: None,
            stream_raw_sha256: None,
        }
    }
    /// Whether this persisted item represents a finalized record rather than a
    /// mid-stream `kite_stream` checkpoint.
    pub fn is_stream_final(&self) -> bool {
        self.stream_final.unwrap_or(true)
    }
    pub fn with_selected_skills(mut self, skills: &[composer::skills::Skill]) -> Self {
        self.skill_labels = skills
            .iter()
            .map(|skill| SkillLabel {
                name: skill.name.clone(),
                label: skill
                    .display_name
                    .clone()
                    .unwrap_or_else(|| skill.name.clone()),
            })
            .collect();
        self
    }
    /// Preserve the picker labels when a pending prompt is replaced by its provider echo.
    pub fn inherit_skill_labels(&mut self, previous: &Self) {
        if self
            .skill_labels
            .iter()
            .all(|skill| skill.name == skill.label)
            && skill_context::selection_body(self, &previous.skill_labels).is_some()
        {
            self.skill_labels.clone_from(&previous.skill_labels);
        }
    }
    pub fn text(&self) -> String {
        let parts: Vec<&str> = self
            .blocks
            .iter()
            .filter_map(|block| match block {
                Block::Text(text) => Some(text.as_str()),
                _ => None,
            })
            .collect();
        parts.join("\n")
    }
    pub fn tool(&self) -> Option<&Tool> {
        self.blocks.iter().find_map(|block| match block {
            Block::Tool(tool) => Some(tool),
            _ => None,
        })
    }
    pub fn tool_mut(&mut self) -> Option<&mut Tool> {
        self.blocks.iter_mut().find_map(|block| match block {
            Block::Tool(tool) => Some(tool),
            _ => None,
        })
    }
    pub fn attachments(&self) -> impl Iterator<Item = &composer::Attachment> {
        self.blocks.iter().filter_map(|block| match block {
            Block::Attachment(file) => Some(file),
            _ => None,
        })
    }
    pub fn question_replies(&self) -> impl Iterator<Item = &QuestionReply> {
        self.blocks.iter().filter_map(|block| match block {
            Block::QuestionReply(reply) => Some(reply),
            _ => None,
        })
    }
    /// The readable body: answered questions read as question and answer pairs.
    pub fn display_text(&self) -> String {
        let replies: Vec<QuestionReply> = self.question_replies().cloned().collect();
        if replies.is_empty() {
            self.text()
        } else {
            question_reply_text(&replies)
        }
    }
    pub fn preview_text(&self) -> String {
        match skill_context::selection_body(self, &self.skill_labels) {
            Some(body) if !body.trim().is_empty() => body.to_owned(),
            Some(_) => self
                .skill_labels
                .iter()
                .map(|skill| skill.label.as_str())
                .collect::<Vec<_>>()
                .join(", "),
            None => self.display_text(),
        }
    }
    /// Whether a provider echo carries what this optimistic row sent. IDs differ.
    pub fn same_content(&self, other: &Item) -> bool {
        // A backfilled answer to a different form can have identical text.
        let key = |reply: &QuestionReply| async_input::question_key(&reply.id);
        if !self
            .question_replies()
            .filter_map(key)
            .eq(other.question_replies().filter_map(key))
        {
            return false;
        }
        if self.source_fingerprint.as_ref().is_some_and(|source| {
            composer::envelope::encode(&other.blocks)
                .ok()
                .is_some_and(|text| fingerprint(&text) == *source)
        }) || other.source_fingerprint.as_ref().is_some_and(|source| {
            composer::envelope::encode(&self.blocks)
                .ok()
                .is_some_and(|text| fingerprint(&text) == *source)
        }) {
            return true;
        }
        self.display_text() == other.display_text() && self.attachments().eq(other.attachments())
    }
    pub fn payload_len(&self) -> usize {
        self.blocks.iter().map(Block::payload_len).sum::<usize>()
            + self
                .skill_labels
                .iter()
                .map(|skill| skill.name.len() + skill.label.len())
                .sum::<usize>()
    }
}

/// Saved conversation caches hold items in either shape: reading one written before
/// blocks is reading the user's data, and it is rewritten as blocks on the next save.
#[derive(Deserialize)]
struct StoredItem {
    id: String,
    role: Role,
    #[serde(default)]
    blocks: Option<Vec<Block>>,
    intermediate: bool,
    #[serde(default)]
    origin: Option<ItemOrigin>,
    #[serde(default)]
    source_fingerprint: Option<String>,
    #[serde(default)]
    skill_labels: Vec<SkillLabel>,
    #[serde(default)]
    stream_revision: Option<u64>,
    #[serde(default)]
    stream_final: Option<bool>,
    #[serde(default)]
    stream_raw_bytes: Option<usize>,
    #[serde(default)]
    stream_raw_sha256: Option<String>,
    #[serde(default)]
    text: String,
    #[serde(default)]
    tool: Option<Tool>,
    #[serde(default)]
    question_replies: Vec<QuestionReply>,
}
impl From<StoredItem> for Item {
    fn from(stored: StoredItem) -> Self {
        let blocks = stored.blocks.unwrap_or_else(|| {
            let mut blocks = if stored.question_replies.is_empty() {
                composer::envelope::decode(&stored.text)
            } else {
                stored
                    .question_replies
                    .into_iter()
                    .map(Block::QuestionReply)
                    .collect()
            };
            blocks.extend(stored.tool.map(Block::Tool));
            blocks
        });
        Self {
            id: stored.id,
            role: stored.role,
            blocks,
            intermediate: stored.intermediate,
            origin: stored.origin,
            source_fingerprint: stored.source_fingerprint,
            skill_labels: stored.skill_labels,
            stream_revision: stored.stream_revision,
            stream_final: stored.stream_final,
            stream_raw_bytes: stored.stream_raw_bytes,
            stream_raw_sha256: stored.stream_raw_sha256,
        }
    }
}

impl Item {
    /// Keep original records for paging/cache merges, but expose user-facing
    /// messages and report bodies to native clients instead of machine receipts.
    pub fn presentation(&self) -> std::borrow::Cow<'_, Self> {
        if self.role == Role::User
            && let Some(blocks) = skill_context::project(self)
        {
            return std::borrow::Cow::Owned(Self {
                blocks,
                ..self.clone()
            });
        }
        if self.role == Role::Assistant
            && !self.intermediate
            && let [Block::Text(source)] = self.blocks.as_slice()
            && let Some(text) = presentation::report_markdown(source)
        {
            return std::borrow::Cow::Owned(Self {
                blocks: vec![Block::Text(text)],
                ..self.clone()
            });
        }
        let [Block::Tool(tool)] = self.blocks.as_slice() else {
            return std::borrow::Cow::Borrowed(self);
        };
        if tool.name != "send_message_to_user_async" || tool.failed {
            return std::borrow::Cow::Borrowed(self);
        }
        let Ok(arguments) = serde_json::from_str::<Value>(&tool.arguments) else {
            return std::borrow::Cow::Borrowed(self);
        };
        let Some(text) = arguments["message"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
        else {
            return std::borrow::Cow::Borrowed(self);
        };
        std::borrow::Cow::Owned(Self {
            role: Role::Assistant,
            blocks: vec![Block::Text(text.into())],
            intermediate: false,
            ..self.clone()
        })
    }
}

pub fn fingerprint(text: &str) -> String {
    hex::encode(openssl::sha::sha256(text.as_bytes()))
}

fn computer(name: &str) -> bool {
    let name = name.to_lowercase();
    name == "computer"
        || name == "computer_call"
        || name == "browser"
        || name.starts_with("mcp__tactero")
        || name.starts_with("mcp__playwright")
        || name.starts_with("mcp__computer")
        || name.starts_with("mcp__browser")
}

fn text_content(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.to_owned();
    }
    v.as_array()
        .map(|a| {
            a.iter()
                .filter_map(|x| x["text"].as_str())
                .collect::<Vec<_>>()
                .join("\n")
        })
        .unwrap_or_default()
}

fn codex_text_parts(v: &Value) -> Vec<&str> {
    let Some(blocks) = v.as_array() else {
        return v.as_str().into_iter().collect();
    };
    let mut text = Vec::new();
    let mut i = 0;
    while i < blocks.len() {
        // Codex persists an image wrapper around each native image input. It is
        // transport metadata, not part of the user's text or attachment manifest.
        if blocks[i]["text"]
            .as_str()
            .is_some_and(|s| s.starts_with("<image name=[Image #") && s.ends_with('>'))
            && blocks
                .get(i + 1)
                .is_some_and(|b| b["type"] == "input_image" || b["native_type"] == "input_image")
            && blocks.get(i + 2).is_some_and(|b| b["text"] == "</image>")
        {
            i += 3;
            continue;
        }
        if let Some(value) = blocks[i]["text"].as_str() {
            text.push(value);
        }
        i += 1;
    }
    text
}

pub(crate) fn codex_message_text(v: &Value) -> String {
    codex_text_parts(v).join("\n")
}

fn message_blocks(v: &Value) -> Vec<Block> {
    let Some(parts) = v.as_array() else {
        return composer::envelope::decode(v.as_str().unwrap_or_default());
    };
    // Kite input also contains native copies of images in its attachment
    // envelope. The envelope owns their identity, not those transport copies.
    let mut native_copies = composer::envelope::decode(&codex_message_text(v))
        .iter()
        .filter(|block| matches!(block, Block::Attachment(file) if file.mime.starts_with("image/")))
        .count();
    // Retain a provider content boundary around skill context so a mixed item
    // never hides or relabels the user's neighbouring text or attachments.
    let mut blocks = Vec::new();
    let mut text = Vec::new();
    for (index, part) in parts.iter().enumerate() {
        if part["type"] == "kite_attachment" {
            if native_copies > 0 && part["native_type"] == "input_image" {
                native_copies -= 1;
                continue;
            }
            blocks.extend(composer::envelope::decode(&text.join("\n")));
            text.clear();
            if let Ok(file) = serde_json::from_value(part["file"].clone()) {
                blocks.push(Block::Attachment(file));
            }
        } else if let Some(part) = part["text"].as_str() {
            let image = |value: &Value| {
                value["type"] == "input_image" || value["native_type"] == "input_image"
            };
            let opening = part.starts_with("<image name=[Image #") && part.ends_with('>');
            if opening
                && parts.get(index + 1).is_some_and(image)
                && parts
                    .get(index + 2)
                    .is_some_and(|block| block["text"] == "</image>")
                || part == "</image>"
                    && index >= 2
                    && image(&parts[index - 1])
                    && parts[index - 2]["text"]
                        .as_str()
                        .is_some_and(|text| text.starts_with("<image name=[Image #"))
            {
                continue;
            }
            if skill_context::decode(part).is_some() {
                blocks.extend(composer::envelope::decode(&text.join("\n")));
                text.clear();
                blocks.push(Block::Text(part.into()));
            } else {
                text.push(part);
            }
        }
    }
    blocks.extend(composer::envelope::decode(&text.join("\n")));
    blocks
}

fn add_blocks(items: &mut Vec<Item>, id: String, role: Role, blocks: Vec<Block>) {
    if blocks.is_empty() && role != Role::Error {
        return;
    }
    if let Some(item) = items.iter_mut().find(|m| m.id == id) {
        item.blocks = blocks;
        return;
    }
    items.push(Item::new(id, role, blocks));
}

fn add_text(items: &mut Vec<Item>, id: String, role: Role, text: String) {
    if text.trim().is_empty() && role != Role::Error {
        return;
    }
    add_blocks(items, id, role, composer::envelope::decode(&text));
}

pub(crate) fn extract_tool_locations(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|entry| {
                    entry
                        .as_str()
                        .or_else(|| entry["path"].as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                })
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn fallback_record_id(value: &Value, occurrence: usize, offset: Option<u64>) -> String {
    let base = fingerprint(&value.to_string());
    if occurrence == 0 {
        base
    } else if let Some(off) = offset {
        fingerprint(&format!("{base}:{off}:{occurrence}"))
    } else {
        fingerprint(&format!("{base}#{occurrence}"))
    }
}

fn add_tool(
    items: &mut Vec<Item>,
    id: String,
    name: &str,
    arguments: String,
    arguments_file: Option<composer::Attachment>,
) {
    add_tool_with_meta(
        items,
        id,
        name,
        arguments,
        arguments_file,
        None,
        None,
        Vec::new(),
    );
}

#[allow(clippy::too_many_arguments)]
fn add_tool_with_meta(
    items: &mut Vec<Item>,
    id: String,
    name: &str,
    arguments: String,
    arguments_file: Option<composer::Attachment>,
    title: Option<String>,
    kind: Option<String>,
    locations: Vec<String>,
) {
    if let Some(existing) = items
        .iter_mut()
        .find(|m| m.id == id)
        .and_then(Item::tool_mut)
    {
        if !name.is_empty()
            && (existing.name.is_empty() || existing.name == "tool" || name != "tool")
        {
            existing.name = name.into();
        }
        if !arguments.is_empty() && arguments != "{}" {
            existing.arguments = arguments;
        }
        if arguments_file.is_some() {
            existing.arguments_file = arguments_file;
        }
        if title.as_deref().is_some_and(|t| !t.trim().is_empty()) {
            existing.title = title;
        }
        if kind.as_deref().is_some_and(|k| !k.trim().is_empty()) {
            existing.kind = kind;
        }
        if !locations.is_empty() {
            existing.locations = locations;
        }
        existing.computer |= computer(name);
        return;
    }
    let tool = Tool {
        name: name.into(),
        arguments,
        title: title.filter(|t| !t.trim().is_empty()),
        kind: kind.filter(|k| !k.trim().is_empty()),
        locations,
        arguments_file,
        computer: computer(name),
        ..Default::default()
    };
    items.push(Item::new(id, Role::Tool, vec![Block::Tool(tool)]));
}

fn finish_tool(
    items: &mut Vec<Item>,
    id: &str,
    output: String,
    failed: bool,
    output_file: Option<composer::Attachment>,
) {
    if !items.iter().any(|m| m.id == id) {
        add_tool(items, id.into(), "tool", String::new(), None);
    }
    if let Some(tool) = items
        .iter_mut()
        .find(|m| m.id == id)
        .and_then(Item::tool_mut)
    {
        tool.output = output;
        tool.output_file = output_file;
        tool.complete = true;
        tool.failed = failed;
    }
}

fn finish_tool_media(items: &mut [Item], id: &str, content: &Value) {
    if let Some(item) = items.iter_mut().find(|item| item.id == id) {
        item.blocks
            .retain(|block| !matches!(block, Block::Attachment(_)));
        item.blocks.extend(
            message_blocks(content)
                .into_iter()
                .filter(|block| matches!(block, Block::Attachment(_))),
        );
    }
}

pub fn question_reply_text(replies: &[QuestionReply]) -> String {
    replies
        .iter()
        .map(|r| format!("{}\n{}", r.question, r.answer))
        .collect::<Vec<_>>()
        .join("\n\n")
}

fn model_question_answer(items: &[Item], call: &str, output: &str) -> Option<Vec<QuestionReply>> {
    let tool = items.iter().find(|m| m.id == call)?.tool()?;
    if !matches!(
        tool.name.as_str(),
        "request_user_input" | "request_user_input_async"
    ) {
        return None;
    }
    let arguments: Value = serde_json::from_str(&tool.arguments).ok()?;
    let result: Value = serde_json::from_str(output).ok()?;
    let mut replies = Vec::new();
    for question in arguments["questions"].as_array()? {
        let id = question["id"].as_str()?;
        let values = result["answers"][id]["answers"].as_array()?;
        let text = if question["isSecret"] == true || question["is_secret"] == true {
            "••••".into()
        } else {
            values
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(", ")
        };
        let label = question["header"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(id);
        replies.push(QuestionReply {
            id: format!("{call}/{id}"),
            question: question["question"]
                .as_str()
                .filter(|q| !q.is_empty())
                .unwrap_or(label)
                .into(),
            answer: text,
        });
    }
    if replies.is_empty() {
        None
    } else {
        Some(replies)
    }
}

/// Terminal errors are records in their original turn, independent of page boundaries.
fn turn_error_id(record: &Value) -> Option<String> {
    let payload = &record["payload"];
    if record["type"] != "event_msg"
        || !matches!(
            payload["type"].as_str(),
            Some("task_complete" | "task_aborted")
        )
        || payload.get("error").is_none_or(Value::is_null)
    {
        return None;
    }
    turn_error_item_id(payload["turn_id"].as_str()?)
}

fn turn_error_item_id(turn: &str) -> Option<String> {
    (!turn.is_empty() && turn.len() <= 128).then(|| format!("turn-error-{turn}"))
}

/// Parse bounded JSONL records. Partial writes and non-conversation metadata are ignored.
pub fn parse_history(provider: &str, bytes: &[u8]) -> Vec<Item> {
    let mut items = Vec::new();
    let mut legacy_antigravity_user = None;
    let mut fallback_counts: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
    for line in bytes.split(|b| *b == b'\n') {
        let Ok(mut v) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        let offset = v
            .as_object_mut()
            .and_then(|record| record.remove("_kite_offset"))
            .and_then(|val| val.as_u64());
        let id = v["uuid"]
            .as_str()
            .or_else(|| v["id"].as_str())
            .or_else(|| v["_kite_record_id"].as_str())
            .map(str::to_owned)
            .unwrap_or_else(|| {
                let raw_key = v.to_string();
                let count = fallback_counts.entry(raw_key).or_insert(0);
                let occ = *count;
                *count += 1;
                fallback_record_id(&v, occ, offset)
            });
        match provider {
            "claude" => {
                let kind = v["type"].as_str().unwrap_or_default();
                if !matches!(kind, "user" | "assistant") {
                    continue;
                }
                let body = &v["message"]["content"];
                let role = if kind == "user" {
                    Role::User
                } else {
                    Role::Assistant
                };
                add_blocks(&mut items, id.clone(), role, message_blocks(body));
                if let Some(item) = items.iter_mut().find(|item| item.id == id) {
                    item.source_fingerprint = v["message"]["_kite_content_fingerprint"]
                        .as_str()
                        .map(str::to_owned);
                }
                if kind == "assistant"
                    && body
                        .as_array()
                        .is_some_and(|blocks| blocks.iter().any(|b| b["type"] == "tool_use"))
                    && let Some(item) = items.iter_mut().find(|m| m.id == id)
                {
                    item.intermediate = true;
                }
                if let Some(blocks) = body.as_array() {
                    for block in blocks {
                        match block["type"].as_str() {
                            Some("tool_use") => {
                                if let (Some(call), Some(name)) =
                                    (block["id"].as_str(), block["name"].as_str())
                                {
                                    add_tool(
                                        &mut items,
                                        call.into(),
                                        name,
                                        serde_json::to_string_pretty(&block["input"])
                                            .unwrap_or_default(),
                                        serde_json::from_value(
                                            block["_kite_arguments_file"].clone(),
                                        )
                                        .ok(),
                                    );
                                }
                            }
                            Some("tool_result") => {
                                if let Some(call) = block["tool_use_id"].as_str() {
                                    finish_tool(
                                        &mut items,
                                        call,
                                        text_content(&block["content"]),
                                        block["is_error"].as_bool().unwrap_or(false),
                                        serde_json::from_value(block["_kite_output_file"].clone())
                                            .ok(),
                                    );
                                    finish_tool_media(&mut items, call, &block["content"]);
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            agent if providers::managed(agent) => {
                if let Some(id) = turn_error_id(&v) {
                    add_text(
                        &mut items,
                        id,
                        Role::Error,
                        interaction::error_details(&v["payload"]["error"]).unwrap_or_default(),
                    );
                    continue;
                }
                if v["type"] != "response_item" {
                    continue;
                }
                let p = &v["payload"];
                match p["type"].as_str() {
                    Some("message") => {
                        let role = match p["role"].as_str() {
                            Some("user") => Role::User,
                            Some("assistant") => Role::Assistant,
                            _ => continue,
                        };
                        let text = codex_message_text(&p["content"]);
                        let replies = if role == Role::User {
                            async_input::replies(&text)
                                .map(|replies| {
                                    replies
                                        .into_iter()
                                        .map(|r| QuestionReply {
                                            id: r.question_item_id,
                                            question: r.question,
                                            answer: r.answer,
                                        })
                                        .collect::<Vec<_>>()
                                })
                                .unwrap_or_default()
                        } else {
                            Vec::new()
                        };
                        let text = if replies.is_empty() {
                            text
                        } else {
                            question_reply_text(&replies)
                        };
                        if role == Role::User
                            && (text.starts_with("<environment_context>")
                                || text.starts_with("<turn_aborted>"))
                        {
                            continue;
                        }
                        let item_id = p["id"].as_str().unwrap_or(&id).to_owned();
                        if replies.is_empty() {
                            add_blocks(
                                &mut items,
                                item_id.clone(),
                                role,
                                message_blocks(&p["content"]),
                            );
                        } else {
                            let blocks = replies.into_iter().map(Block::QuestionReply).collect();
                            add_blocks(&mut items, item_id.clone(), role, blocks);
                        }
                        if let Some((index, item)) =
                            items.iter_mut().enumerate().find(|(_, m)| m.id == item_id)
                        {
                            item.source_fingerprint =
                                p["_kite_content_fingerprint"].as_str().map(str::to_owned);
                            if item.role == Role::User && providers::harness_owner(agent) {
                                legacy_antigravity_user = None;
                                if let Some(names) = p.get("_kite_skill_names") {
                                    skill_context::managed_selection(item, names);
                                } else if agent == "antigravity" {
                                    legacy_antigravity_user = Some(index);
                                }
                            }
                            if item.role == Role::Assistant {
                                item.intermediate =
                                    p["phase"] == "commentary" || p["channel"] == "commentary";
                                if let Some(rev) = p["_kite_stream_revision"].as_u64() {
                                    item.stream_revision = Some(rev);
                                }
                                if let Some(fin) = p["_kite_stream_final"].as_bool() {
                                    item.stream_final = Some(fin);
                                }
                                if let Some(raw_bytes) = p["_kite_stream_raw_bytes"]
                                    .as_u64()
                                    .and_then(|n| usize::try_from(n).ok())
                                {
                                    item.stream_raw_bytes = Some(raw_bytes);
                                }
                                if let Some(raw_sha256) = p["_kite_stream_raw_sha256"]
                                    .as_str()
                                    .filter(|s| {
                                        s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
                                    })
                                    .map(str::to_ascii_lowercase)
                                {
                                    item.stream_raw_sha256 = Some(raw_sha256);
                                }
                            }
                        }
                    }
                    Some("image_generation_call") => {
                        let image_id = p["id"].as_str().unwrap_or(&id).to_owned();
                        let files = p["_kite_images"]
                            .as_array()
                            .and_then(|_| {
                                serde_json::from_value::<Vec<composer::Attachment>>(
                                    p["_kite_images"].clone(),
                                )
                                .ok()
                            })
                            .unwrap_or_default();
                        let label = if !files.is_empty() {
                            ""
                        } else if p["_kite_image_error"].is_string() {
                            "图片加载失败，请重试同步"
                        } else if p["status"] == "failed" {
                            "图片生成失败"
                        } else if p["status"] == "completed" {
                            "生成图片暂不可用"
                        } else {
                            "正在生成图片…"
                        };
                        let mut blocks = Vec::with_capacity(files.len() + 1);
                        if !label.is_empty() {
                            blocks.push(Block::Text(label.into()));
                        }
                        blocks.extend(files.into_iter().map(Block::Attachment));
                        add_blocks(&mut items, image_id, Role::Assistant, blocks);
                    }
                    Some("function_call" | "custom_tool_call" | "computer_call") => {
                        if let Some(call) = p["call_id"].as_str() {
                            let name = p["name"].as_str().unwrap_or("computer_call");
                            if name == "Run swarm"
                                && let Some(index) = legacy_antigravity_user
                            {
                                skill_context::recover_swarm(&mut items[index], call);
                            }
                            let args = p["arguments"]
                                .as_str()
                                .or_else(|| p["input"].as_str())
                                .map(str::to_owned)
                                .unwrap_or_else(|| p["action"].to_string());
                            let title = p["title"].as_str().map(str::to_owned);
                            let kind = p["kind"].as_str().map(str::to_owned);
                            let locations = extract_tool_locations(&p["locations"]);
                            add_tool_with_meta(
                                &mut items,
                                call.into(),
                                name,
                                args,
                                serde_json::from_value(p["_kite_arguments_file"].clone()).ok(),
                                title,
                                kind,
                                locations,
                            );
                        }
                    }
                    Some(
                        "function_call_output" | "custom_tool_call_output" | "computer_call_output",
                    ) => {
                        if let Some(call) = p["call_id"].as_str() {
                            let output = text_content(&p["output"]);
                            let answer = model_question_answer(&items, call, &output);
                            finish_tool(
                                &mut items,
                                call,
                                output,
                                p["failed"].as_bool().unwrap_or(false),
                                serde_json::from_value(p["_kite_output_file"].clone()).ok(),
                            );
                            finish_tool_media(&mut items, call, &p["output"]);
                            if let Some(answer) = answer {
                                let blocks = answer.into_iter().map(Block::QuestionReply).collect();
                                add_blocks(
                                    &mut items,
                                    format!("{call}-answer"),
                                    Role::User,
                                    blocks,
                                );
                            }
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    if provider == "codex" {
        resolve_skill_labels(&mut items, |item| item);
    }
    items
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Choice {
    pub label: String,
    pub keys: Vec<String>,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Approval {
    pub id: String,
    pub prompt: String,
    pub explanation: Option<String>,
    pub command: Option<String>,
    pub working_directory: Option<String>,
    pub operation: Option<String>,
    pub details: Vec<ApprovalDetail>,
    pub choices: Vec<Choice>,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalDetail {
    pub name: String,
    pub value: String,
}

/// Only expose numbered choices from an actually blocked terminal. Never invent approval semantics.
pub fn terminal_choices(blocked: bool, provider: &str, text: &str) -> Option<Approval> {
    if !blocked || !matches!(provider, "claude" | "codex") {
        return None;
    }
    let mut choices = Vec::new();
    let mut selected = None;
    for line in text.lines() {
        let line = line.trim();
        let marked = line.starts_with(['❯', '›']);
        let line = line.trim_start_matches(['❯', '›']).trim();
        let Some((number, label)) = line.split_once(". ") else {
            continue;
        };
        if number.len() != 1
            || !matches!(number.as_bytes()[0], b'1'..=b'9')
            || label.trim().is_empty()
        {
            continue;
        }
        if number.parse::<usize>().ok() != Some(choices.len() + 1) {
            choices.clear();
            selected = None;
        }
        if number != (choices.len() + 1).to_string() {
            continue;
        }
        if marked {
            selected = Some(choices.len());
        }
        choices.push(Choice {
            label: label.trim().into(),
            keys: Vec::new(),
        });
    }
    if !(2..=9).contains(&choices.len()) {
        return None;
    }
    let selected = selected?;
    for (index, choice) in choices.iter_mut().enumerate() {
        let direction = if index < selected { "Up" } else { "Down" };
        choice.keys = std::iter::repeat_n(direction.to_owned(), index.abs_diff(selected))
            .chain(["Enter".to_owned()])
            .collect();
    }
    let lower = text.to_lowercase();
    if !["proceed", "allow", "permission", "approve", "确认", "允许"]
        .iter()
        .any(|s| lower.contains(s))
    {
        return None;
    }
    Some(Approval {
        id: fingerprint(text),
        prompt: text.into(),
        explanation: None,
        command: None,
        working_directory: None,
        operation: None,
        details: vec![],
        choices,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn async_messages_are_readable_before_and_after_delivery_without_changing_history() {
        let text = "可以。**共享配置**保存在 `node.json`。\n\n接下来继续验证。";
        let call = serde_json::json!({"type":"response_item","payload":{"type":"function_call","call_id":"async-message","name":"send_message_to_user_async","arguments":serde_json::json!({"message":text}).to_string()}});
        let output = serde_json::json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"async-message","output":"{\"accepted\":true}"}});
        for records in [
            call.to_string(),
            format!("{call}\n{output}\n{call}\n{output}"),
        ] {
            let messages = parse_history("codex", records.as_bytes());
            assert_eq!(messages.len(), 1);
            let original = &messages[0];
            let displayed = original.presentation();
            assert_eq!(displayed.id, "async-message");
            assert_eq!(displayed.role, Role::Assistant);
            assert_eq!(displayed.text(), text);
            assert!(!displayed.intermediate);
            assert!(displayed.tool().is_none());
            assert_eq!(original.role, Role::Tool);
            assert_eq!(
                original.tool().as_ref().unwrap().name,
                "send_message_to_user_async"
            );

            // Previously cached tool records gain the same presentation offline.
            let restored: Item =
                serde_json::from_slice(&serde_json::to_vec(original).unwrap()).unwrap();
            assert_eq!(restored.presentation(), displayed);
        }
    }

    #[test]
    fn malformed_async_messages_failed_delivery_and_other_tools_keep_their_details() {
        for (name, arguments, failed) in [
            ("send_message_to_user_async", "not json", false),
            ("send_message_to_user_async", "{}", false),
            ("send_message_to_user_async", r#"{"message":null}"#, false),
            ("send_message_to_user_async", r#"{"message":42}"#, false),
            ("send_message_to_user_async", r#"{"message":"  "}"#, false),
            ("send_message_to_user_async", r#"{"message":"hello"}"#, true),
            (
                "mcp__other__send_message_to_user_async",
                r#"{"message":"hello"}"#,
                false,
            ),
            ("exec_command", r#"{"message":"hello"}"#, false),
            (
                "request_user_input_async",
                r#"{"questions":[{"title":"Choose"}]}"#,
                false,
            ),
        ] {
            let mut messages = Vec::new();
            add_tool(&mut messages, "call".into(), name, arguments.into(), None);
            finish_tool(&mut messages, "call", "receipt".into(), failed, None);
            assert!(matches!(
                messages[0].presentation(),
                std::borrow::Cow::Borrowed(_)
            ));
            assert_eq!(messages[0].presentation().as_ref(), &messages[0]);
        }
    }

    #[test]
    fn failed_turns_remain_distinct_history_records_after_continuation() {
        let failure = serde_json::json!({"type":"event_msg","payload":{"type":"task_complete","turn_id":"failed-turn","last_agent_message":null,"error":{"message":"Selected model is at capacity. Please try a different model.","codex_error_info":"server_overloaded"}}});
        let next = serde_json::json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"continued"}]}});
        let bytes = format!("{failure}\n{failure}\n{next}\n");
        let messages = parse_history("codex", bytes.as_bytes());
        assert_eq!(messages.len(), 2);
        assert_eq!(messages[0].id, "turn-error-failed-turn");
        assert_eq!(messages[0].role, Role::Error);
        assert!(messages[0].text().starts_with("server_overloaded:"));
        assert!(messages[0].tool().is_none());
        assert!(!messages[0].intermediate);
        assert_eq!(messages[1].text(), "continued");
        let restored: Vec<Item> =
            serde_json::from_slice(&serde_json::to_vec(&messages).unwrap()).unwrap();
        assert_eq!(restored, messages);
    }

    #[test]
    fn successful_turns_and_user_cancellations_do_not_invent_history_errors() {
        for payload in [
            serde_json::json!({"type":"task_complete","turn_id":"success","error":null}),
            serde_json::json!({"type":"task_complete","turn_id":"success"}),
            serde_json::json!({"type":"task_aborted","turn_id":"cancelled"}),
        ] {
            let record = serde_json::json!({"type":"event_msg","payload":payload});
            assert!(parse_history("codex", record.to_string().as_bytes()).is_empty());
        }
        let record = serde_json::json!({"type":"event_msg","payload":{"type":"task_complete","turn_id":"no-details","error":{}}});
        let messages = parse_history("codex", record.to_string().as_bytes());
        assert_eq!(messages[0].role, Role::Error);
        assert!(messages[0].text().is_empty());
    }

    #[test]
    fn selected_skill_instructions_are_presented_separately_from_user_prompts() {
        let context = "<skill>\n<name>report</name>\n<path>/skills/report/SKILL.md</path>\nWrite a report.\n</skill>";
        let wire = |role: &str, text: &str| {
            serde_json::json!({"type":"response_item","payload":{"type":"message","role":role,"content":[{"type":"input_text","text":text}]}}).to_string()
        };
        let lines = [
            wire("user", "$report\n\nSummarize changes"),
            wire("user", context),
            wire("assistant", context),
            wire("user", "Explain <skill> tags"),
        ]
        .join("\n");
        let items = parse_history("codex", lines.as_bytes());
        assert_eq!(items.len(), 4);
        assert_eq!(items[0].text(), "$report\n\nSummarize changes");
        assert!(
            matches!(items[1].presentation().blocks.as_slice(), [Block::SkillContext { name, .. }] if name == "report")
        );
        assert_eq!(items[1].text(), context);
        assert_eq!(items[2].role, Role::Assistant);
        assert_eq!(items[2].text(), context);
        assert_eq!(items[3].text(), "Explain <skill> tags");
    }
    #[test]
    fn generated_images_render_as_assistant_attachments_with_stable_identity() {
        let bytes = br#"{"type":"response_item","_kite_offset":100,"payload":{"type":"image_generation_call","id":"ig-test","status":"completed","_kite_images":[{"id":"abc","name":"generated.png","mime":"image/png","size":1024,"path":"kite-image:abc"}]}}
{"type":"response_item","payload":{"type":"message","id":"final","role":"assistant","content":[{"text":"Here is your image"}]}}
"#;
        let items = parse_history("codex", bytes);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].id, "ig-test");
        assert_eq!(items[0].role, Role::Assistant);
        assert!(!items[0].intermediate);
        assert!(items[0].text().is_empty());
        assert_eq!(
            items[0].attachments().next().unwrap().path,
            "kite-image:abc"
        );
        assert_eq!(items[1].id, "final");
        let failed = parse_history("codex", br#"{"type":"response_item","payload":{"type":"image_generation_call","id":"bad","status":"failed"}}"#);
        assert_eq!(failed.len(), 1);
        assert!(!failed[0].text().is_empty());
    }
    #[test]
    fn actual_model_question_answers_are_retained_as_user_replies() {
        let input = serde_json::json!({"type":"response_item","payload":{"type":"function_call","call_id":"question","name":"request_user_input","arguments":serde_json::json!({"questions":[{"id":"colour","header":"Colour"}]}).to_string()}});
        let output = serde_json::json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"question","output":serde_json::json!({"answers":{"colour":{"answers":["Blue"]}}}).to_string()}});
        let items = parse_history("codex", format!("{input}\n{output}\n").as_bytes());
        assert_eq!(items.len(), 2);
        assert_eq!(items[1].role, Role::User);
        assert_eq!(items[1].display_text(), "Colour\nBlue");
        let reply = items[1].question_replies().next().unwrap();
        assert_eq!(reply.question, "Colour");
        assert_eq!(reply.answer, "Blue");
        assert!(items[0].tool().unwrap().complete);
    }
    #[test]
    fn identical_answers_to_different_async_questions_are_not_the_same_echo() {
        let answer = |kind: &str, call: &str, index: u64| {
            Item::new(
                format!("{call}-{index}"),
                Role::User,
                vec![Block::QuestionReply(QuestionReply {
                    id: serde_json::json!([kind, call, index]).to_string(),
                    question: "Budget?".into(),
                    answer: "$1".into(),
                })],
            )
        };
        let local = answer("request_user_input_async", "budget", 0);
        assert!(!local.same_content(&answer("request_user_input_async", "older", 0)));
        assert!(!local.same_content(&answer("request_user_input_async", "budget", 1)));
        // Managed history can use the Codex namespace for an ask_question reply.
        assert!(local.same_content(&answer("ask_question", "budget", 0)));
    }

    #[test]
    fn async_question_replies_keep_each_question_paired_with_its_answer() {
        let replies = serde_json::json!([
            {"questionItemId":"[\"request_user_input_async\",\"call-1\",0]","question":"Which colour?","answer":"Blue"},
            {"questionItemId":"[\"request_user_input_async\",\"call-1\",1]","question":"Which size?","answer":"Large"}
        ]);
        let body = format!(
            "<send_user_message_question_reply>\n{replies}\n</send_user_message_question_reply>"
        );
        let event = serde_json::json!({"type":"response_item","payload":{"type":"message","id":"reply-1","role":"user","content":[{"text":body}]}});
        let items = parse_history("codex", event.to_string().as_bytes());
        assert_eq!(items.len(), 1);
        let replies: Vec<_> = items[0].question_replies().collect();
        assert_eq!(replies.len(), 2);
        assert_eq!(replies[0].question, "Which colour?");
        assert_eq!(replies[0].answer, "Blue");
        assert_eq!(replies[1].question, "Which size?");
        assert_eq!(replies[1].answer, "Large");
        assert!(!items[0].display_text().contains("questionItemId"));
        let restored: Item =
            serde_json::from_str(&serde_json::to_string(&items[0]).unwrap()).unwrap();
        assert_eq!(restored, items[0]);
        let ordinary = serde_json::json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"Which colour?\nBlue"}]}});
        assert!(
            parse_history("codex", ordinary.to_string().as_bytes())[0]
                .question_replies()
                .next()
                .is_none()
        );
    }
    #[test]
    fn blocking_question_history_retains_the_full_prompt_and_masks_secret_answers() {
        let input = serde_json::json!({"type":"response_item","payload":{"type":"function_call","call_id":"q","name":"request_user_input","arguments":serde_json::json!({"questions":[{"id":"key","header":"Key","question":"Enter your key","isSecret":true}]}).to_string()}});
        let output = serde_json::json!({"type":"response_item","payload":{"type":"function_call_output","call_id":"q","output":serde_json::json!({"answers":{"key":{"answers":["private-key"]}}}).to_string()}});
        let items = parse_history("codex", format!("{input}\n{output}\n").as_bytes());
        let reply = items[1].question_replies().next().unwrap();
        assert_eq!(reply.question, "Enter your key");
        assert_eq!(reply.answer, "••••");
        assert!(!items[1].display_text().contains("private-key"));
        // Old saved records still deserialize; no history is discarded during upgrade.
        let old: Item = serde_json::from_value(serde_json::json!({"id":"old","role":"User","text":"hello","intermediate":false,"tool":null})).unwrap();
        assert_eq!(old.blocks, vec![Block::Text("hello".into())]);
    }
    #[test]
    fn empty_progress_does_not_hide_a_final_reply_and_commentary_is_classified() {
        let data=br#"{"id":"a","type":"response_item","payload":{"id":"answer","type":"message","role":"assistant","channel":"final","content":[{"text":"answer"}]}}
{"id":"empty","type":"response_item","payload":{"type":"message","role":"assistant","channel":"commentary","content":[]}}
{"id":"p","type":"response_item","payload":{"id":"progress","type":"message","role":"assistant","phase":"commentary","content":[{"text":"checking"}]}}"#;
        let items = parse_history("codex", data);
        assert_eq!(items.len(), 2);
        assert!(!items[0].intermediate);
        assert!(items[1].intermediate);
    }
    #[test]
    fn antigravity_mcp_titles_do_not_publish_raw_arguments_as_activity() {
        let mut tool = Tool {
            name: "MCP Tool desktop_type".into(),
            arguments: r#"{"Arguments":{"text":"private"},"ServerName":"desktop","ToolName":"desktop_type"}"#.into(),
            output: "Error: rejected".into(),
            complete: true,
            failed: true,
            computer: false,
            ..Default::default()
        };
        assert_eq!(tool.activity().kind, ActivityKind::Desktop);
        assert_eq!(tool.activity().intent, None);
        assert_eq!(tool.activity().phase, ToolPhase::Failed);
        tool.name = "MCP tool result".into();
        assert_eq!(tool.activity().kind, ActivityKind::Desktop);
        assert_eq!(tool.output, "Error: rejected");
        assert!(tool.failed && tool.arguments.contains("private"));
        tool.name = "Run mcp_kite_kite_desktop".into();
        tool.arguments = r#"{"toolSummary":"Capture desktop","params":{"x":50}}"#.into();
        assert_eq!(tool.activity().kind, ActivityKind::Desktop);
        assert_eq!(tool.activity().intent.as_deref(), Some("Capture desktop"));
        tool.arguments = r#"{"toolSummary":"MCP Tool Result","toolAction":"Inspect"}"#.into();
        assert_eq!(tool.activity().intent.as_deref(), Some("Inspect"));
        tool.name = "exec_command".into();
        tool.arguments = r#"{"cmd":"cargo test"}"#.into();
        assert_eq!(tool.activity().kind, ActivityKind::Test);
        assert_eq!(tool.activity().intent, None);
        assert_eq!(tool.activity().target.as_deref(), Some("cargo"));
    }

    #[test]
    fn claude_links_real_tool_results_without_user_bubbles_for_tool_output() {
        let data = br#"{"type":"user","uuid":"u","message":{"content":"hello"}}
{"type":"assistant","uuid":"a","message":{"content":[{"type":"text","text":"Opening"},{"type":"tool_use","id":"t","name":"computer","input":{"action":"click"}}]}}
{"type":"user","uuid":"r","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"done"}]}}
{"type":"assistant","uuid":"partial""#;
        let m = parse_history("claude", data);
        assert_eq!(m.len(), 3);
        let t = m[2].tool().unwrap();
        assert!(t.complete && t.computer);
        assert_eq!(t.output, "done");
    }
    #[test]
    fn codex_ignores_metadata_and_correlates_calls() {
        let data = br#"{"type":"session_meta","payload":{"id":"session"}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"test"}]}}
{"type":"response_item","payload":{"type":"function_call","call_id":"c","name":"exec_command","arguments":"{}"}}
{"type":"response_item","payload":{"type":"function_call_output","call_id":"c","output":"ok"}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]}}"#;
        let m = parse_history("codex", data);
        assert_eq!(m.len(), 3);
        assert!(m[1].tool().unwrap().complete);
        assert_eq!(m[2].text(), "done");
    }
    #[test]
    fn codex_native_image_wrappers_do_not_break_attachment_reconciliation() {
        let files = vec![composer::Attachment {
            id: "f".into(),
            name: "photo.png".into(),
            mime: "image/png".into(),
            size: 12,
            path: "/home/user/photo.png".into(),
        }];
        let text = composer::envelope::encode(&[
            Block::Text("Describe".into()),
            Block::Attachment(files[0].clone()),
        ])
        .unwrap();
        let input = serde_json::json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":text},{"type":"input_text","text":"<image name=[Image #1] path=\"/home/user/photo.png\">"},{"type":"input_image","image_url":"data:image/png;base64,AA=="},{"type":"input_text","text":"</image>"}]}});
        let items = parse_history("codex", input.to_string().as_bytes());
        assert_eq!(items[0].text(), "Describe");
        assert_eq!(items[0].attachments().cloned().collect::<Vec<_>>(), files);
    }
    #[test]
    fn saved_items_of_either_shape_restore_the_same_blocks() {
        let file = composer::Attachment {
            id: "f".into(),
            name: "notes.txt".into(),
            mime: "text/plain".into(),
            size: 5,
            path: "/uploads/notes.txt".into(),
        };
        let sent = Item::new(
            "sent".into(),
            Role::User,
            vec![Block::Text("Read".into()), Block::Attachment(file.clone())],
        );
        let old: Item = serde_json::from_value(serde_json::json!({
            "id":"sent","role":"User","intermediate":false,"tool":null,
            "text":composer::envelope::encode(&sent.blocks).unwrap()
        }))
        .unwrap();
        assert_eq!(old, sent);
        let tool = Tool {
            name: "Bash".into(),
            arguments: "ls".into(),
            output: "done".into(),
            complete: true,
            failed: false,
            computer: false,
            ..Default::default()
        };
        let old: Item = serde_json::from_value(serde_json::json!({
            "id":"call","role":"Tool","text":"","intermediate":false,"tool":tool
        }))
        .unwrap();
        assert_eq!(old.tool(), Some(&tool));
        assert_eq!(old.blocks.len(), 1);
        let reply = QuestionReply {
            id: "q".into(),
            question: "Which?".into(),
            answer: "This".into(),
        };
        let old: Item = serde_json::from_value(serde_json::json!({
            "id":"answer","role":"User","text":"Which?\nThis","intermediate":false,"tool":null,
            "question_replies":[reply]
        }))
        .unwrap();
        assert_eq!(old.blocks, vec![Block::QuestionReply(reply)]);
        for item in [sent, old] {
            let saved = serde_json::to_string(&item).unwrap();
            assert_eq!(serde_json::from_str::<Item>(&saved).unwrap(), item);
        }
    }
    #[test]
    fn an_embedded_snapshot_keeps_its_nested_blocks_and_origin() {
        let origin = ItemOrigin {
            conversation: "source".into(),
            item: "first".into(),
        };
        let mut item = Item::new(
            "embed".into(),
            Role::User,
            vec![Block::Embed(Reference::Snapshot {
                origin: origin.clone(),
                captured_ms: 5,
                blocks: vec![Block::Text("copied".into())],
            })],
        );
        item.origin = Some(origin);
        assert_eq!(item.payload_len(), 6);
        let saved = serde_json::to_string(&item).unwrap();
        assert_eq!(serde_json::from_str::<Item>(&saved).unwrap(), item);
    }
    #[test]
    fn approval_requires_blocked_state_and_explicit_actual_choices() {
        let t = "Do you want to proceed?\n ❯ 1. Yes\n  2. No";
        assert!(terminal_choices(false, "claude", t).is_none());
        let a = terminal_choices(true, "claude", t).unwrap();
        assert_eq!(a.choices[0].keys, ["Enter"]);
        assert_eq!(a.choices[1].keys, ["Down", "Enter"]);
        assert!(terminal_choices(true, "claude", "Proceed?\n 1. Yes\n 2. No").is_none());
        assert_ne!(a.id, fingerprint("different question"));
        assert!(terminal_choices(true, "claude", "ordinary output").is_none());
    }

    #[test]
    fn duplicate_anonymous_messages_get_distinct_ids_and_acp_tool_updates_merge() {
        let data = br#"{"type":"response_item","_kite_offset":10,"payload":{"type":"message","role":"user","content":[{"text":"ok"}]}}
{"type":"response_item","_kite_offset":50,"payload":{"type":"message","role":"user","content":[{"text":"ok"}]}}
{"type":"response_item","_kite_offset":100,"payload":{"type":"function_call","call_id":"acp-1","name":"tool","arguments":"{}"}}
{"type":"response_item","_kite_offset":150,"payload":{"type":"function_call","call_id":"acp-1","name":"edit_file","title":"Edit README.md","kind":"edit","locations":[{"path":"README.md","line":1}],"arguments":"{\"path\":\"README.md\"}"}}
"#;
        let items = parse_history("codex", data);
        assert_eq!(items.len(), 3);
        assert_ne!(items[0].id, items[1].id);
        assert_eq!(items[0].text(), "ok");
        assert_eq!(items[1].text(), "ok");
        let tool = items[2].tool().unwrap();
        assert_eq!(tool.name, "edit_file");
        assert_eq!(tool.title.as_deref(), Some("Edit README.md"));
        assert_eq!(tool.kind.as_deref(), Some("edit"));
        assert_eq!(tool.locations, vec!["README.md".to_owned()]);
        let act = tool.activity();
        assert_eq!(act.kind, ActivityKind::Edit);
        assert_eq!(act.target.as_deref(), Some("README.md"));
    }
}

#[cfg(test)]
mod complete_history_tests {
    use super::*;
    #[test]
    fn full_records_and_repeated_text_are_not_cut_to_the_render_window() {
        let long = "完整内容 ".repeat(12000);
        let mut rows = Vec::new();
        for i in 0..1000 {
            rows.push(serde_json::json!({"id":format!("m-{i}"),"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":if i==0 {&long}else{"same repeated body"}}]}}).to_string());
        }
        let parsed = parse_history("codex", rows.join("\n").as_bytes());
        assert_eq!(parsed.len(), 1000);
        assert_eq!(parsed[0].text(), long);
        assert_eq!(parsed[999].id, "m-999");
    }

    #[test]
    fn literal_kite_tag_quotes_in_user_history_are_preserved_verbatim() {
        let rows = [
            serde_json::json!({
                "id": "u-1",
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [
                        {"type": "input_text", "text": "请解释 <kite-todo-delta>必须保留这段</kite-todo-delta> 的含义"}
                    ]
                }
            })
            .to_string(),
            serde_json::json!({
                "id": "u-2",
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "role": "user",
                    "content": [
                        {"type": "input_text", "text": "<kite-todo-delta>仅含标签的真实用户输入</kite-todo-delta>"}
                    ]
                }
            })
            .to_string(),
        ];
        let parsed = parse_history("codex", rows.join("\n").as_bytes());
        assert_eq!(parsed.len(), 2);
        assert_eq!(
            parsed[0].text(),
            "请解释 <kite-todo-delta>必须保留这段</kite-todo-delta> 的含义"
        );
        assert_eq!(
            parsed[1].text(),
            "<kite-todo-delta>仅含标签的真实用户输入</kite-todo-delta>"
        );
    }
}
