//! Read-only Antigravity native Swarm inspection over the host SSH bridge.
use super::*;
use kite_agent::{Block, Item, Role, Tool};
use serde::Deserialize;

const SWARM_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_SWARM_BYTES: usize = 2 * 1024 * 1024;
const MAX_MEMBERS: usize = 256;
const MAX_THREADS: usize = 64;
const MAX_MESSAGES: usize = 400;
const MAX_ALERTS: usize = 64;
const MAX_CHANNELS: usize = 64;
const MAX_EDGES: usize = 512;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SwarmStatus {
    Empty,
    Ready,
    Unchanged,
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmGoal {
    pub title: String,
    pub line: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmPhase {
    pub label: String,
    pub index: u32,
    pub total: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SwarmCounts {
    pub active: u32,
    pub waiting: u32,
    pub killed: u32,
    pub done_tasks: u32,
    pub total_tasks: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmChannel {
    pub name: String,
    pub topic: String,
    pub archived: bool,
    pub message_count: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmMember {
    pub name: String,
    pub conversation_id: String,
    pub role: String,
    pub status: String,
    pub waiting_on: Option<String>,
    pub parked: bool,
    pub wake_mode: String,
    pub model: String,
    pub workspace_mode: String,
    pub killed: bool,
    pub system_role: bool,
    pub task_title: String,
    pub steps: u32,
    pub posts: u32,
    pub unread: u32,
    pub last_read_seq: u32,
    pub last_post_seq: u32,
    pub last_post_time: String,
    pub activity: String,
    pub activity_kind: String,
    pub activity_tool: Option<kite_agent::ToolActivity>,
    pub issue_kind: Option<String>,
    pub issue_detail: Option<String>,
    pub updated_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmTask {
    pub id: String,
    pub title: String,
    pub owner: String,
    pub state: String,
    pub note: String,
    pub live_activity: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmThread {
    pub id: String,
    pub title: String,
    pub goal: String,
    pub state: String,
    pub done_count: u32,
    pub total_count: u32,
    pub members: Vec<String>,
    pub tasks: Vec<SwarmTask>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmAlert {
    pub id: String,
    pub kind: String,
    pub severity: String,
    pub title: String,
    pub detail: String,
    pub member: Option<String>,
    pub seq: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmMessage {
    pub seq: u32,
    pub agent: String,
    pub text: String,
    pub time: String,
    pub time_ms: i64,
    pub channel: String,
    pub mentions: Vec<String>,
    pub is_broadcast: bool,
    pub is_done: bool,
    pub is_control: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmEdge {
    pub from: String,
    pub to: String,
    pub count: u32,
    pub direct: u32,
    pub via_all: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SwarmSnapshot {
    pub status: SwarmStatus,
    pub etag: String,
    pub swarm_id: String,
    pub title: String,
    pub conversation_id: String,
    pub current_member: String,
    pub head_seq: u32,
    pub finished: bool,
    pub updated_ms: i64,
    pub goal: Option<SwarmGoal>,
    pub headline: String,
    pub phase: Option<SwarmPhase>,
    pub counts: SwarmCounts,
    pub channels: Vec<SwarmChannel>,
    pub members: Vec<SwarmMember>,
    pub threads: Vec<SwarmThread>,
    pub alerts: Vec<SwarmAlert>,
    pub messages: Vec<SwarmMessage>,
    pub messages_offset: u32,
    pub total_messages: u32,
    pub unread_after_seq: u32,
    pub edges: Vec<SwarmEdge>,
}

impl SwarmSnapshot {
    pub fn empty() -> Self {
        Self::with_status(SwarmStatus::Empty)
    }

    pub fn unavailable() -> Self {
        Self::with_status(SwarmStatus::Unavailable)
    }

    fn with_status(status: SwarmStatus) -> Self {
        Self {
            status,
            etag: String::new(),
            swarm_id: String::new(),
            title: String::new(),
            conversation_id: String::new(),
            current_member: String::new(),
            head_seq: 0,
            finished: false,
            updated_ms: 0,
            goal: None,
            headline: String::new(),
            phase: None,
            counts: SwarmCounts::default(),
            channels: Vec::new(),
            members: Vec::new(),
            threads: Vec::new(),
            alerts: Vec::new(),
            messages: Vec::new(),
            messages_offset: 0,
            total_messages: 0,
            unread_after_seq: 0,
            edges: Vec::new(),
        }
    }
}

#[derive(Deserialize)]
struct WireGoal {
    #[serde(default)]
    title: String,
    #[serde(default)]
    line: String,
}

#[derive(Deserialize)]
struct WirePhase {
    #[serde(default)]
    label: String,
    #[serde(default)]
    index: u32,
    #[serde(default)]
    total: u32,
}

#[derive(Deserialize, Default)]
struct WireCounts {
    #[serde(default)]
    active: u32,
    #[serde(default)]
    waiting: u32,
    #[serde(default)]
    killed: u32,
    #[serde(default)]
    done_tasks: u32,
    #[serde(default)]
    total_tasks: u32,
}

#[derive(Deserialize)]
struct WireChannel {
    #[serde(default)]
    name: String,
    #[serde(default)]
    topic: String,
    #[serde(default)]
    archived: bool,
    #[serde(default)]
    message_count: u32,
}

#[derive(Deserialize)]
struct WireActivityTool {
    #[serde(default)]
    name: String,
    #[serde(default)]
    arguments: String,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    kind: Option<String>,
    #[serde(default)]
    locations: Vec<serde_json::Value>,
}

#[derive(Deserialize)]
struct WireMember {
    #[serde(default)]
    name: String,
    #[serde(default)]
    conversation_id: String,
    #[serde(default)]
    role: String,
    #[serde(default)]
    status: String,
    #[serde(default)]
    waiting_on: Option<String>,
    #[serde(default)]
    parked: bool,
    #[serde(default)]
    wake_mode: String,
    #[serde(default)]
    model: String,
    #[serde(default)]
    workspace_mode: String,
    #[serde(default)]
    killed: bool,
    #[serde(default)]
    system_role: bool,
    #[serde(default)]
    task_title: String,
    #[serde(default)]
    steps: u32,
    #[serde(default)]
    posts: u32,
    #[serde(default)]
    unread: u32,
    #[serde(default)]
    last_read_seq: u32,
    #[serde(default)]
    last_post_seq: u32,
    #[serde(default)]
    last_post_time: String,
    #[serde(default)]
    activity: String,
    #[serde(default)]
    activity_kind: String,
    #[serde(default)]
    activity_tool: Option<WireActivityTool>,
    #[serde(default)]
    issue_kind: Option<String>,
    #[serde(default)]
    issue_detail: Option<String>,
    #[serde(default)]
    updated_ms: i64,
}

#[derive(Deserialize)]
struct WireTask {
    #[serde(default)]
    id: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    owner: String,
    #[serde(default)]
    state: String,
    #[serde(default)]
    note: String,
    #[serde(default)]
    live_activity: Option<String>,
}

#[derive(Deserialize)]
struct WireThread {
    #[serde(default)]
    id: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    goal: String,
    #[serde(default)]
    state: String,
    #[serde(default)]
    done_count: u32,
    #[serde(default)]
    total_count: u32,
    #[serde(default)]
    members: Vec<String>,
    #[serde(default)]
    tasks: Vec<WireTask>,
}

#[derive(Deserialize)]
struct WireAlert {
    #[serde(default)]
    id: String,
    #[serde(default)]
    kind: String,
    #[serde(default)]
    severity: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    detail: String,
    #[serde(default)]
    member: Option<String>,
    #[serde(default)]
    seq: Option<u32>,
}

#[derive(Deserialize)]
struct WireMessage {
    #[serde(default)]
    seq: u32,
    #[serde(default)]
    agent: String,
    #[serde(default)]
    text: String,
    #[serde(default)]
    time: String,
    #[serde(default)]
    time_ms: i64,
    #[serde(default)]
    channel: String,
    #[serde(default)]
    mentions: Vec<String>,
    #[serde(default)]
    is_broadcast: bool,
    #[serde(default)]
    is_done: bool,
    #[serde(default)]
    is_control: bool,
}

#[derive(Deserialize)]
struct WireEdge {
    #[serde(default)]
    from: String,
    #[serde(default)]
    to: String,
    #[serde(default)]
    count: u32,
    #[serde(default)]
    direct: u32,
    #[serde(default)]
    via_all: u32,
}

#[derive(Deserialize)]
struct WireSnapshot {
    status: String,
    #[serde(default)]
    etag: String,
    #[serde(default)]
    swarm_id: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    conversation_id: String,
    #[serde(default)]
    current_member: String,
    #[serde(default)]
    head_seq: u32,
    #[serde(default)]
    finished: bool,
    #[serde(default)]
    updated_ms: i64,
    #[serde(default)]
    goal: Option<WireGoal>,
    #[serde(default)]
    headline: String,
    #[serde(default)]
    phase: Option<WirePhase>,
    #[serde(default)]
    counts: WireCounts,
    #[serde(default)]
    channels: Vec<WireChannel>,
    #[serde(default)]
    members: Vec<WireMember>,
    #[serde(default)]
    threads: Vec<WireThread>,
    #[serde(default)]
    alerts: Vec<WireAlert>,
    #[serde(default)]
    messages: Vec<WireMessage>,
    #[serde(default)]
    messages_offset: u32,
    #[serde(default)]
    total_messages: u32,
    #[serde(default)]
    unread_after_seq: u32,
    #[serde(default)]
    edges: Vec<WireEdge>,
}

#[derive(Deserialize)]
struct WireTranscriptTool {
    #[serde(default)]
    name: String,
    #[serde(default)]
    arguments: String,
    #[serde(default)]
    output: String,
    #[serde(default)]
    complete: bool,
    #[serde(default)]
    failed: bool,
}

#[derive(Deserialize)]
struct WireTranscriptItem {
    #[serde(default)]
    id: String,
    #[serde(default)]
    role: String,
    #[serde(default)]
    text: String,
    #[serde(default)]
    intermediate: bool,
    #[serde(default)]
    tool: Option<WireTranscriptTool>,
}

#[derive(Deserialize)]
struct WireMemberTranscript {
    #[serde(default)]
    items: Vec<WireTranscriptItem>,
    #[serde(default)]
    has_older: bool,
}

fn valid_uuid_ref(value: &str) -> bool {
    value.len() == 36 && value.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
}

fn valid_member_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .next()
            .is_some_and(|b| b.is_ascii_alphanumeric())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn valid_etag(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b':' | b'-' | b'_'))
}

pub(crate) fn parse_swarm_snapshot(bytes: &[u8]) -> Result<SwarmSnapshot, AppError> {
    if bytes.len() > MAX_SWARM_BYTES {
        return Err(AppError::State("swarm snapshot exceeds size limit".into()));
    }
    let wire: WireSnapshot = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid swarm snapshot payload".into()))?;
    let status = match wire.status.as_str() {
        "ready" => SwarmStatus::Ready,
        "empty" => SwarmStatus::Empty,
        "unchanged" => SwarmStatus::Unchanged,
        _ => return Err(AppError::State("unknown swarm snapshot status".into())),
    };
    if wire.members.len() > MAX_MEMBERS
        || wire.threads.len() > MAX_THREADS
        || wire.messages.len() > MAX_MESSAGES
        || wire.alerts.len() > MAX_ALERTS
        || wire.channels.len() > MAX_CHANNELS
        || wire.edges.len() > MAX_EDGES
    {
        return Err(AppError::State("swarm snapshot exceeds bounds".into()));
    }
    Ok(SwarmSnapshot {
        status,
        etag: wire.etag,
        swarm_id: wire.swarm_id,
        title: wire.title,
        conversation_id: wire.conversation_id,
        current_member: wire.current_member,
        head_seq: wire.head_seq,
        finished: wire.finished,
        updated_ms: wire.updated_ms,
        goal: wire.goal.map(|g| SwarmGoal {
            title: g.title,
            line: g.line,
        }),
        headline: wire.headline,
        phase: wire.phase.map(|p| SwarmPhase {
            label: p.label,
            index: p.index,
            total: p.total,
        }),
        counts: SwarmCounts {
            active: wire.counts.active,
            waiting: wire.counts.waiting,
            killed: wire.counts.killed,
            done_tasks: wire.counts.done_tasks,
            total_tasks: wire.counts.total_tasks,
        },
        channels: wire
            .channels
            .into_iter()
            .map(|c| SwarmChannel {
                name: c.name,
                topic: c.topic,
                archived: c.archived,
                message_count: c.message_count,
            })
            .collect(),
        members: wire
            .members
            .into_iter()
            .map(|m| {
                let activity_tool = m.activity_tool.map(|raw| {
                    let locations = raw
                        .locations
                        .iter()
                        .filter_map(|loc| {
                            loc.as_str()
                                .or_else(|| loc["path"].as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_owned)
                        })
                        .collect();
                    let tool = Tool {
                        name: raw.name,
                        arguments: raw.arguments,
                        title: raw.title,
                        kind: raw.kind,
                        locations,
                        complete: false,
                        failed: false,
                        ..Default::default()
                    };
                    kite_agent::derive_tool_activity(&tool, kite_agent::ToolPhase::Running)
                });
                // Clients render `activity_tool` locally; never feed Rust-formatted prose
                // into FFI `activity` when `activity_tool` is present (B-13).
                let activity = if activity_tool.is_some() {
                    String::new()
                } else {
                    m.activity
                };
                SwarmMember {
                    name: m.name,
                    conversation_id: m.conversation_id,
                    role: m.role,
                    status: m.status,
                    waiting_on: m.waiting_on,
                    parked: m.parked,
                    wake_mode: m.wake_mode,
                    model: m.model,
                    workspace_mode: m.workspace_mode,
                    killed: m.killed,
                    system_role: m.system_role,
                    task_title: m.task_title,
                    steps: m.steps,
                    posts: m.posts,
                    unread: m.unread,
                    last_read_seq: m.last_read_seq,
                    last_post_seq: m.last_post_seq,
                    last_post_time: m.last_post_time,
                    activity,
                    activity_kind: m.activity_kind,
                    activity_tool,
                    issue_kind: m.issue_kind,
                    issue_detail: m.issue_detail,
                    updated_ms: m.updated_ms,
                }
            })
            .collect(),
        threads: wire
            .threads
            .into_iter()
            .map(|t| SwarmThread {
                id: t.id,
                title: t.title,
                goal: t.goal,
                state: t.state,
                done_count: t.done_count,
                total_count: t.total_count,
                members: t.members,
                tasks: t
                    .tasks
                    .into_iter()
                    .map(|task| SwarmTask {
                        id: task.id,
                        title: task.title,
                        owner: task.owner,
                        state: task.state,
                        note: task.note,
                        live_activity: task.live_activity,
                    })
                    .collect(),
            })
            .collect(),
        alerts: wire
            .alerts
            .into_iter()
            .map(|a| SwarmAlert {
                id: a.id,
                kind: a.kind,
                severity: a.severity,
                title: a.title,
                detail: a.detail,
                member: a.member,
                seq: a.seq,
            })
            .collect(),
        messages: wire
            .messages
            .into_iter()
            .map(|m| SwarmMessage {
                seq: m.seq,
                agent: m.agent,
                text: m.text,
                time: m.time,
                time_ms: m.time_ms,
                channel: m.channel,
                mentions: m.mentions,
                is_broadcast: m.is_broadcast,
                is_done: m.is_done,
                is_control: m.is_control,
            })
            .collect(),
        messages_offset: wire.messages_offset,
        total_messages: wire.total_messages,
        unread_after_seq: wire.unread_after_seq,
        edges: wire
            .edges
            .into_iter()
            .map(|e| SwarmEdge {
                from: e.from,
                to: e.to,
                count: e.count,
                direct: e.direct,
                via_all: e.via_all,
            })
            .collect(),
    })
}

pub(crate) fn parse_member_transcript(bytes: &[u8]) -> Result<SubagentInspection, AppError> {
    if bytes.len() > MAX_SWARM_BYTES {
        return Err(AppError::State(
            "swarm member transcript exceeds size limit".into(),
        ));
    }
    let wire: WireMemberTranscript = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid swarm member transcript".into()))?;
    let mut items = Vec::with_capacity(wire.items.len());
    for entry in wire.items.into_iter().take(200) {
        let role = match entry.role.as_str() {
            "user" => Role::User,
            "assistant" => Role::Assistant,
            "tool" => Role::Tool,
            "error" => Role::Error,
            _ => continue,
        };
        let mut blocks = Vec::new();
        if let Some(tool) = entry.tool {
            blocks.push(Block::Tool(Tool {
                name: tool.name,
                arguments: tool.arguments,
                output: tool.output,
                complete: tool.complete,
                failed: tool.failed,
                computer: false,
                ..Default::default()
            }));
        } else if !entry.text.is_empty() {
            blocks.push(Block::Text(entry.text));
        }
        if blocks.is_empty() {
            continue;
        }
        let mut item = Item::new(entry.id, role, blocks);
        item.intermediate = entry.intermediate;
        items.push(item);
    }
    Ok(SubagentInspection {
        items,
        has_older: wire.has_older,
    })
}

fn harness_thread_for_antigravity(record: &kite_agent::sessions::Record) -> Option<String> {
    if record.provider != "antigravity" {
        return None;
    }
    let reference = record.reference.as_ref()?;
    if reference.source == "kite:harness"
        && reference.agent == "antigravity"
        && reference.kind == "id"
        && valid_uuid_ref(&reference.value)
    {
        Some(reference.value.clone())
    } else {
        None
    }
}

impl AppCore {
    pub async fn antigravity_swarm(
        self: &Arc<Self>,
        host: String,
        session_id: String,
        etag: Option<String>,
        before: Option<u32>,
    ) -> Result<SwarmSnapshot, AppError> {
        let core = self.clone();
        dispatch(async move {
            let c = core.connection()?;
            if c.host.id != host {
                return Err(AppError::State("workspace changed".into()));
            }
            let Some(record) = core.session_record(&host, &session_id) else {
                return Ok(SwarmSnapshot::empty());
            };
            if record.provider != "antigravity" {
                return Err(AppError::State(
                    "swarm panel is only available for Antigravity sessions".into(),
                ));
            }
            let Some(thread) = harness_thread_for_antigravity(&record) else {
                return Ok(SwarmSnapshot::empty());
            };
            let mut args = format!("antigravity-swarm --thread {}", composer::quote(&thread));
            if let Some(tag) = etag.as_deref().filter(|s| valid_etag(s)) {
                args.push_str(&format!(" --name {}", composer::quote(tag)));
            }
            if let Some(offset) = before {
                args.push_str(&format!(" --before {}", offset));
            }
            let output = tokio::time::timeout(
                SWARM_TIMEOUT,
                c.ssh.exec(&composer::helper_command(&args), &[]),
            )
            .await
            .map_err(|_| AppError::State("swarm request timed out".into()))??;
            if output.exit_status != Some(0) {
                return Ok(SwarmSnapshot::unavailable());
            }
            parse_swarm_snapshot(&output.stdout)
        })
        .await
    }

    pub async fn inspect_swarm_member(
        self: &Arc<Self>,
        host: String,
        session_id: String,
        member_name: String,
    ) -> Result<SubagentInspection, AppError> {
        let core = self.clone();
        dispatch(async move {
            if !valid_member_name(&member_name) {
                return Err(AppError::State("invalid swarm member name".into()));
            }
            let c = core.connection()?;
            if c.host.id != host {
                return Err(AppError::State("workspace changed".into()));
            }
            let record = core
                .session_record(&host, &session_id)
                .ok_or_else(|| AppError::State("Antigravity session unavailable".into()))?;
            let thread = harness_thread_for_antigravity(&record)
                .ok_or_else(|| AppError::State("Antigravity harness unavailable".into()))?;
            let args = format!(
                "antigravity-swarm-member --thread {} --name {}",
                composer::quote(&thread),
                composer::quote(&member_name)
            );
            let output = tokio::time::timeout(
                SWARM_TIMEOUT,
                c.ssh.exec(&composer::helper_command(&args), &[]),
            )
            .await
            .map_err(|_| AppError::State("swarm member transcript timed out".into()))??;
            if output.exit_status != Some(0) {
                return Err(AppError::State(
                    "swarm member transcript unavailable".into(),
                ));
            }
            parse_member_transcript(&output.stdout)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_ready_swarm_snapshot_and_unchanged_fast_path() {
        let raw = br#"{
            "status": "ready",
            "etag": "abc123",
            "swarm_id": "1712381d-0924-4dcd-a31c-4ba43ac5c1ee",
            "title": "Parser Swarm",
            "conversation_id": "1712381d-0924-4dcd-a31c-4ba43ac5c1ee",
            "current_member": "coordinator",
            "head_seq": 3,
            "finished": false,
            "updated_ms": 1700000000000,
            "goal": { "title": "Fix parser", "line": "Keep all tests green" },
            "headline": "In flight",
            "counts": { "active": 1, "waiting": 1, "killed": 0, "done_tasks": 1, "total_tasks": 2 },
            "channels": [{ "name": "main", "topic": "", "archived": false, "message_count": 3 }],
            "members": [{
                "name": "parser",
                "conversation_id": "22222222-2222-4222-8222-222222222222",
                "role": "worker",
                "status": "working",
                "parked": false,
                "wake_mode": "working",
                "model": "gemini-4-neon-xhigh",
                "workspace_mode": "share",
                "killed": false,
                "system_role": false,
                "task_title": "Rewrite lexer",
                "steps": 12,
                "posts": 2,
                "unread": 0,
                "last_read_seq": 3,
                "last_post_seq": 2,
                "last_post_time": "2026-12-10 10:00:00",
                "activity": "Running cargo test",
                "activity_kind": "tool",
                "updated_ms": 1700000000000
            }],
            "threads": [{
                "id": "t-1",
                "title": "Lexer",
                "goal": "Zero-copy",
                "state": "running",
                "done_count": 1,
                "total_count": 2,
                "members": ["parser"],
                "tasks": [{
                    "id": "plan-parser",
                    "title": "Rewrite lexer",
                    "owner": "parser",
                    "state": "running",
                    "note": "Working on tokens",
                    "live_activity": "Running cargo test"
                }]
            }],
            "alerts": [],
            "messages": [{
                "seq": 1,
                "agent": "coordinator",
                "text": "@parser Please start",
                "time": "2026-12-10 09:59:00",
                "time_ms": 1699999940000,
                "channel": "main",
                "mentions": ["parser"],
                "is_broadcast": false,
                "is_done": false,
                "is_control": false
            }],
            "messages_offset": 0,
            "total_messages": 1,
            "unread_after_seq": 0,
            "edges": [{ "from": "coordinator", "to": "parser", "count": 1, "direct": 1, "via_all": 0 }]
        }"#;
        let snap = parse_swarm_snapshot(raw).unwrap();
        assert_eq!(snap.status, SwarmStatus::Ready);
        assert_eq!(snap.title, "Parser Swarm");
        assert_eq!(snap.members.len(), 1);
        assert_eq!(snap.members[0].activity, "Running cargo test");
        assert_eq!(snap.threads.len(), 1);
        assert_eq!(snap.messages.len(), 1);
        assert_eq!(snap.edges.len(), 1);

        let unchanged = parse_swarm_snapshot(br#"{"status":"unchanged","etag":"abc123"}"#).unwrap();
        assert_eq!(unchanged.status, SwarmStatus::Unchanged);
        assert_eq!(unchanged.etag, "abc123");
    }

    #[test]
    fn parses_member_transcript_into_kite_items_and_validates_names() {
        let raw = br#"{
            "member": "parser",
            "conversation_id": "22222222-2222-4222-8222-222222222222",
            "has_older": true,
            "items": [
                { "id": "u1", "role": "user", "text": "Fix bug", "intermediate": false },
                { "id": "t1", "role": "tool", "text": "", "intermediate": true, "tool": {
                    "name": "run_command", "arguments": "{\"CommandLine\":\"cargo test\"}",
                    "output": "ok", "complete": true, "failed": false
                }},
                { "id": "a1", "role": "assistant", "text": "Done!", "intermediate": false }
            ]
        }"#;
        let inspection = parse_member_transcript(raw).unwrap();
        assert!(inspection.has_older);
        assert_eq!(inspection.items.len(), 3);
        assert_eq!(inspection.items[0].role, Role::User);
        assert_eq!(inspection.items[1].role, Role::Tool);
        assert!(inspection.items[1].tool().is_some());
        assert_eq!(inspection.items[2].role, Role::Assistant);

        assert!(valid_member_name("android-worker"));
        assert!(valid_member_name("coordinator"));
        assert!(!valid_member_name("../secret"));
        assert!(!valid_member_name(""));
    }

    #[test]
    fn accepts_deadline_bearing_etag_and_enforces_snapshot_size_cap() {
        let timed_etag = "a1b2c3d4e5f60718293a4b5c:1700000600000";
        assert!(valid_etag(timed_etag));
        assert!(!valid_etag(""));
        assert!(!valid_etag("bad tag with spaces"));
        assert!(!valid_etag("tag;rm -rf /"));
        assert!(!valid_etag(&"a".repeat(129)));

        let raw_unchanged = format!(r#"{{"status":"unchanged","etag":"{timed_etag}"}}"#);
        let unchanged = parse_swarm_snapshot(raw_unchanged.as_bytes()).unwrap();
        assert_eq!(unchanged.status, SwarmStatus::Unchanged);
        assert_eq!(unchanged.etag, timed_etag);

        let oversized = vec![b' '; MAX_SWARM_BYTES + 1];
        assert!(parse_swarm_snapshot(&oversized).is_err());
    }

    #[test]
    fn harness_thread_resolution_rejects_non_antigravity_providers_including_pi() {
        let thread = "12345678-1234-1234-1234-123456789abc";
        let mut agy = kite_agent::sessions::Record::draft(
            "agy-1".into(),
            "antigravity".into(),
            "AGY".into(),
            None,
            1,
        );
        agy.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:harness".into(),
            agent: "antigravity".into(),
            kind: "id".into(),
            value: thread.into(),
        });
        assert_eq!(
            harness_thread_for_antigravity(&agy).as_deref(),
            Some(thread)
        );

        let mut pi =
            kite_agent::sessions::Record::draft("pi-1".into(), "pi".into(), "Pi".into(), None, 1);
        pi.reference = Some(kite_terminal::api::AgentSession {
            source: "kite:harness".into(),
            agent: "pi".into(),
            kind: "id".into(),
            value: thread.into(),
        });
        assert!(harness_thread_for_antigravity(&pi).is_none());
    }

    #[test]
    fn derives_semantic_activity_from_wire_activity_tool() {
        let raw = br#"{
            "status": "ready",
            "etag": "e1",
            "swarm_id": "s1",
            "title": "Swarm",
            "conversation_id": "c1",
            "current_member": "coordinator",
            "head_seq": 1,
            "finished": false,
            "updated_ms": 10,
            "headline": "Running",
            "counts": { "active": 1, "waiting": 0, "killed": 0, "done_tasks": 0, "total_tasks": 1 },
            "channels": [],
            "members": [{
                "name": "worker",
                "conversation_id": "c2",
                "role": "worker",
                "status": "working",
                "activity": "",
                "activity_kind": "tool",
                "activity_tool": {
                    "name": "exec_command",
                    "arguments": "{\"cmd\":\"cargo test -p kite-app\"}"
                }
            }],
            "threads": [],
            "alerts": [],
            "messages": [],
            "edges": []
        }"#;
        let snap = parse_swarm_snapshot(raw).unwrap();
        let m = &snap.members[0];
        let act = m.activity_tool.as_ref().expect("activity_tool derived");
        assert_eq!(act.kind, kite_agent::ActivityKind::Test);
        assert_eq!(act.target.as_deref(), Some("kite-app"));
        // B-13: Rust leaves `activity` empty when `activity_tool` is present; clients format locally.
        assert_eq!(m.activity, "");
    }
}
