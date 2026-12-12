//! herdr-core (`hc`) CLI JSON adapter over an existing SSH connection.
//!
//! Normalizes `herdr-core` terminal addresses (e.g. `t1`) into Kite's shared
//! [`Agent`] DTO without modifying Herdr TUI (`herdr 0.9.5`) behavior.

use std::sync::Arc;
use std::time::Duration;

use kite_ssh::Session;
use serde_json::Value;

use crate::api::{Agent, AgentSession, ApiError};
use crate::shell_quote;

/// Capability token reported when a host speaks the `hc` (`herdr-core`) CLI.
pub const HERDR_CORE_CAPABILITY: &str = "herdr-core-cli-v1";

const DEADLINE: Duration = Duration::from_secs(15);
const MAX_RESPONSE: usize = 2 * 1024 * 1024;
const MAX_PROMPT_BYTES: usize = 65536;
const MAX_ENRICH_LIVE: usize = 64;
const MAX_GET_CONCURRENCY: usize = 4;

enum TerminalDetail {
    Found(Value),
    NotFound,
    Unavailable,
}

/// Client speaking the `hc` (`herdr-core`) CLI over SSH exec channels.
#[derive(Clone)]
pub struct HcClient {
    session: Arc<Session>,
    hc_path: String,
    pub(crate) bridge: Option<Arc<crate::api::Api>>,
}

impl HcClient {
    pub fn new(session: Arc<Session>, hc_path: &str) -> Self {
        Self {
            session,
            hc_path: hc_path.to_owned(),
            bridge: None,
        }
    }

    /// A capable Node verifies owner/thread identities before returning a terminal.
    pub fn with_node(session: Arc<Session>, hc_path: &str) -> Self {
        let bridge = Some(Arc::new(crate::api::Api::new(session.clone(), hc_path)));
        Self {
            session,
            hc_path: hc_path.into(),
            bridge,
        }
    }

    pub fn path(&self) -> &str {
        &self.hc_path
    }

    async fn exec_hc(&self, args: &str, stdin: &[u8]) -> Result<kite_ssh::ExecOutput, ApiError> {
        let command = format!("{} {args}", shell_quote(&self.hc_path));
        let output = tokio::time::timeout(DEADLINE, self.session.exec(&command, stdin))
            .await
            .map_err(|_| ApiError::Timeout)??;
        if output.stdout.len() > MAX_RESPONSE {
            return Err(ApiError::Protocol("oversized hc response"));
        }
        Ok(output)
    }

    pub async fn ping(&self) -> Result<String, ApiError> {
        let output = self.exec_hc("--version", &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_unavailable".into(),
                details: bounded_error_output(&output),
            });
        }
        let line = String::from_utf8_lossy(&output.stdout)
            .lines()
            .next()
            .unwrap_or_default()
            .trim()
            .to_owned();
        if line.is_empty() {
            return Err(ApiError::Protocol("missing hc version"));
        }
        Ok(line)
    }

    pub async fn agents(&self) -> Result<Vec<Agent>, ApiError> {
        if let Some(api) = &self.bridge {
            return api.agents().await;
        }
        let output = self.exec_hc("ls --json", &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_ls_failed".into(),
                details: bounded_error_output(&output),
            });
        }
        let mut rows = extract_hc_rows(&output.stdout)?;
        // Real `herdr-core` `ls --json` omits `labels`, `foreground`, and
        // object `status`; enrich live terminals via bounded concurrent
        // `get <addr> --json` calls while validating all handles upfront.
        let mut to_enrich = Vec::new();
        for (index, row) in rows.iter().enumerate() {
            let Some(raw_id) = raw_terminal_id(row) else {
                continue;
            };
            let handle = normalize_handle(raw_id)?;
            let finished = row["state"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case("finished"));
            let already_enriched = row.get("labels").is_some() && row.get("foreground").is_some();
            if !finished && !already_enriched && to_enrich.len() < MAX_ENRICH_LIVE {
                to_enrich.push((index, handle.to_owned()));
            }
        }

        let mut omitted = vec![false; rows.len()];
        if !to_enrich.is_empty() {
            let permits = Arc::new(tokio::sync::Semaphore::new(MAX_GET_CONCURRENCY));
            let mut join_set = tokio::task::JoinSet::new();
            for (index, handle) in to_enrich {
                let client = self.clone();
                let permits = Arc::clone(&permits);
                join_set.spawn(async move {
                    let _permit = permits.acquire_owned().await.ok();
                    let detail = client.fetch_terminal_detail(&handle).await;
                    (index, detail)
                });
            }
            while let Some(joined) = join_set.join_next().await {
                let Ok((index, outcome)) = joined else {
                    continue;
                };
                match outcome {
                    Ok(TerminalDetail::Found(detail)) => {
                        rows[index] = merge_terminal_detail(&rows[index], &detail);
                    }
                    Ok(TerminalDetail::NotFound) => {
                        omitted[index] = true;
                    }
                    Ok(TerminalDetail::Unavailable) => {}
                    Err(ApiError::Ssh(error)) => {
                        join_set.abort_all();
                        return Err(ApiError::Ssh(error));
                    }
                    Err(ApiError::Io(error)) => {
                        join_set.abort_all();
                        return Err(ApiError::Io(error));
                    }
                    Err(_) => {}
                }
            }
        }

        let mut agents = Vec::with_capacity(rows.len());
        for (index, row) in rows.iter().enumerate() {
            if omitted[index] {
                continue;
            }
            if let Some(agent) = parse_hc_row(row)? {
                agents.push(agent);
            }
        }
        Ok(agents)
    }

    async fn fetch_terminal_detail(&self, handle: &str) -> Result<TerminalDetail, ApiError> {
        let output = self.exec_hc(&format_get_args(handle), &[]).await?;
        if output.exit_status == Some(0) {
            return match serde_json::from_slice::<Value>(&output.stdout) {
                Ok(value) => Ok(TerminalDetail::Found(value)),
                Err(_) => Ok(TerminalDetail::Unavailable),
            };
        }
        if is_not_found_response(&output) {
            return Ok(TerminalDetail::NotFound);
        }
        Ok(TerminalDetail::Unavailable)
    }

    pub async fn read_agent(&self, target: &str) -> Result<String, ApiError> {
        let handle = normalize_handle(target)?;
        if let Some(api) = &self.bridge {
            return api.read_agent(&format!("hc:{handle}")).await;
        }
        let output = self.exec_hc(&format_read_args(handle), &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_read_failed".into(),
                details: bounded_error_output(&output),
            });
        }
        parse_hc_read(&output.stdout)
    }

    pub async fn read_pane(&self, pane: &str) -> Result<String, ApiError> {
        self.read_agent(pane).await
    }

    pub async fn prompt_agent(&self, target: &str, text: &str) -> Result<(), ApiError> {
        let handle = normalize_handle(target)?;
        validate_prompt(text)?;
        if let Some(api) = &self.bridge {
            return api.prompt_agent(&format!("hc:{handle}"), text).await;
        }
        // `herdr-core` `send` pastes text and presses Enter; `--` prevents text
        // starting with `-` from being parsed by clap as a flag.
        let output = self.exec_hc(&format_send_args(handle, text), &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_send_failed".into(),
                details: bounded_error_output(&output),
            });
        }
        Ok(())
    }

    pub async fn send_keys(&self, target: &str, keys: &[String]) -> Result<(), ApiError> {
        let handle = normalize_handle(target)?;
        validate_keys(keys)?;
        if let Some(api) = &self.bridge {
            return api.send_keys(&format!("hc:{handle}"), keys).await;
        }
        let output = self.exec_hc(&format_keys_args(handle, keys), &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_keys_failed".into(),
                details: bounded_error_output(&output),
            });
        }
        Ok(())
    }
}

fn format_get_args(handle: &str) -> String {
    format!("get {} --json", shell_quote(handle))
}

fn format_read_args(handle: &str) -> String {
    format!("read --json -- {}", shell_quote(handle))
}

fn format_send_args(handle: &str, text: &str) -> String {
    format!(
        "send --json {} -- {}",
        shell_quote(handle),
        shell_quote(text)
    )
}

fn format_keys_args(handle: &str, keys: &[String]) -> String {
    let quoted: Vec<String> = keys.iter().map(|key| shell_quote(key)).collect();
    format!(
        "keys --json {} -- {}",
        shell_quote(handle),
        quoted.join(" ")
    )
}

fn is_not_found_response(output: &kite_ssh::ExecOutput) -> bool {
    if output.exit_status == Some(3) {
        return true;
    }
    for stream in [&output.stderr, &output.stdout] {
        if let Ok(value) = serde_json::from_slice::<Value>(stream)
            && value["error"]["kind"]
                .as_str()
                .is_some_and(|kind| kind.eq_ignore_ascii_case("not_found"))
        {
            return true;
        }
    }
    false
}

fn merge_terminal_detail(base: &Value, detail: &Value) -> Value {
    let detail_obj = detail
        .get("terminal")
        .and_then(Value::as_object)
        .or_else(|| detail.as_object());
    let Some(detail_obj) = detail_obj else {
        return base.clone();
    };
    let mut merged = base.as_object().cloned().unwrap_or_default();
    for (key, value) in detail_obj {
        if !value.is_null() {
            merged.insert(key.clone(), value.clone());
        }
    }
    Value::Object(merged)
}

fn bounded_error_output(output: &kite_ssh::ExecOutput) -> String {
    let source = if !output.stderr.is_empty() {
        &output.stderr
    } else {
        &output.stdout
    };
    String::from_utf8_lossy(source)
        .trim()
        .chars()
        .take(512)
        .collect()
}

/// Validates and unwraps an `hc` terminal address (accepts either `t1` or `hc:t1`).
pub fn normalize_handle(target: &str) -> Result<&str, ApiError> {
    let raw = target.strip_prefix("hc:").unwrap_or(target);
    if raw.is_empty()
        || raw.len() > 64
        || raw.starts_with('-')
        || !raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
    {
        return Err(ApiError::Protocol("invalid hc terminal handle"));
    }
    Ok(raw)
}

fn validate_prompt(text: &str) -> Result<(), ApiError> {
    if text.len() > MAX_PROMPT_BYTES {
        return Err(ApiError::Protocol("hc prompt too large"));
    }
    if text.contains('\0') {
        return Err(ApiError::Protocol("hc prompt contains NUL byte"));
    }
    Ok(())
}

fn validate_keys(keys: &[String]) -> Result<(), ApiError> {
    if keys.is_empty() || keys.len() > 16 {
        return Err(ApiError::Protocol("invalid hc key sequence"));
    }
    for key in keys {
        if key.is_empty()
            || key.len() > 32
            || key.starts_with('-')
            || !key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'+'))
        {
            return Err(ApiError::Protocol("invalid hc key name"));
        }
    }
    Ok(())
}

fn normalize_status(raw: Option<&str>) -> String {
    match raw.unwrap_or("idle").trim().to_ascii_lowercase().as_str() {
        "running" | "working" | "busy" | "active" => "working".into(),
        "blocked" | "waiting" | "waiting_approval" | "needs_input" | "needs_attention"
        | "approval" | "permission" => "blocked".into(),
        "done" | "exited" | "completed" | "stopped" | "finished" => "done".into(),
        "failed" | "error" | "crashed" => "failed".into(),
        "idle" | "ready" | "live" | "" => "idle".into(),
        other => other.chars().take(32).collect(),
    }
}

fn extract_status(row: &Value) -> String {
    if let Some(raw) = row["agent_status"]
        .as_str()
        .or_else(|| row["program_status"].as_str())
        .or_else(|| row["status"].as_str())
        .or_else(|| {
            row["status"]
                .as_object()
                .and_then(|obj| obj.get("state").or_else(|| obj.get("status")))
                .and_then(Value::as_str)
        })
    {
        return normalize_status(Some(raw));
    }
    // `herdr-core` `state` is terminal lifecycle (`"live"` | `"finished"`), not agent status.
    match row["state"]
        .as_str()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "finished" | "exited" | "stopped" => "done".into(),
        _ => "idle".into(),
    }
}

fn detect_provider(item: &Value) -> Option<String> {
    if let Some(label_agent) = item["labels"]
        .as_object()
        .and_then(|labels| labels.get("kite_agent"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        && let Some(known) = known_provider(&label_agent.to_ascii_lowercase())
    {
        return Some(known.into());
    }
    if let Some(app) = item["status"]
        .as_object()
        .and_then(|obj| obj.get("app"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        && let Some(known) = known_provider(&app.to_ascii_lowercase())
    {
        return Some(known.into());
    }
    if let Some(fg) = item["foreground"].as_object() {
        if let Some(name) = fg
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && let Some(known) = known_provider(&name.to_ascii_lowercase())
        {
            return Some(known.into());
        }
        if let Some(argv) = fg.get("argv").and_then(Value::as_array) {
            for part in argv.iter().take(4) {
                if let Some(token) = part.as_str()
                    && let Some(known) = known_provider(&token.to_ascii_lowercase())
                {
                    return Some(known.into());
                }
            }
        }
    }
    for key in ["agent", "provider", "program", "kind"] {
        if let Some(value) = item[key].as_str().map(str::trim).filter(|s| !s.is_empty())
            && let Some(known) = known_provider(&value.to_ascii_lowercase())
        {
            return Some(known.into());
        }
    }
    if let Some(cmd) = item["command"].as_str() {
        let lower = cmd.to_ascii_lowercase();
        if let Some(known) = known_provider(&lower) {
            return Some(known.into());
        }
    }
    if let Some(parts) = item["command"]
        .as_array()
        .or_else(|| item["argv"].as_array())
    {
        for part in parts.iter().take(4) {
            if let Some(token) = part.as_str() {
                let lower = token.to_ascii_lowercase();
                if let Some(known) = known_provider(&lower) {
                    return Some(known.into());
                }
            }
        }
    }
    None
}

fn known_provider(value: &str) -> Option<&'static str> {
    let base = value.rsplit('/').next().unwrap_or(value);
    if base == "codex" || base.starts_with("codex ") {
        Some("codex")
    } else if base == "claude" || base.starts_with("claude ") || base == "claude-code" {
        Some("claude")
    } else {
        None
    }
}

fn parse_agent_session(item: &Value, provider: Option<&str>) -> Option<AgentSession> {
    if let Some(obj) = item.get("agent_session").and_then(Value::as_object) {
        let agent = obj
            .get("agent")
            .and_then(Value::as_str)
            .or(provider)
            .map(str::to_owned)?;
        let value = obj
            .get("value")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())?
            .to_owned();
        let kind = obj
            .get("kind")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or("id")
            .to_owned();
        let source = obj
            .get("source")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| format!("hc:{agent}"));
        return Some(AgentSession {
            source,
            agent,
            kind,
            value,
        });
    }
    let provider = provider?;
    if let Some(id) = item["labels"]
        .as_object()
        .and_then(|labels| labels.get("kite_session_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Some(AgentSession {
            source: format!("hc:{provider}"),
            agent: provider.to_owned(),
            kind: "id".into(),
            value: id.to_owned(),
        });
    }
    for key in [
        "agent_session_id",
        "thread_id",
        "session_id",
        "provider_session_id",
    ] {
        if let Some(id) = item[key].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            return Some(AgentSession {
                source: format!("hc:{provider}"),
                agent: provider.to_owned(),
                kind: "id".into(),
                value: id.to_owned(),
            });
        }
    }
    None
}

fn raw_terminal_id(row: &Value) -> Option<&str> {
    row["address"]
        .as_str()
        .or_else(|| row["id"].as_str())
        .or_else(|| row["terminal_id"].as_str())
        .filter(|s| !s.is_empty())
}

fn extract_hc_rows(bytes: &[u8]) -> Result<Vec<Value>, ApiError> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let value: Value = serde_json::from_slice(bytes)?;
    let rows = if let Some(list) = value.as_array() {
        list.as_slice()
    } else if let Some(list) = value
        .get("terminals")
        .or_else(|| value.get("sessions"))
        .or_else(|| value.get("agents"))
        .or_else(|| value.get("items"))
        .and_then(Value::as_array)
    {
        list.as_slice()
    } else {
        return Err(ApiError::Protocol("expected hc terminal list"));
    };
    if rows.len() > 1024 {
        return Err(ApiError::Protocol("hc terminal list exceeds limit"));
    }
    Ok(rows.to_vec())
}

fn parse_hc_row(row: &Value) -> Result<Option<Agent>, ApiError> {
    let Some(raw_id) = raw_terminal_id(row) else {
        return Ok(None);
    };
    let handle = normalize_handle(raw_id)?;
    let provider = detect_provider(row);
    let agent_session = parse_agent_session(row, provider.as_deref());
    let effective_provider = agent_session.as_ref().map(|s| s.agent.clone()).or(provider);
    let workspace_id = row["workspace_id"]
        .as_str()
        .or_else(|| row["session"].as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("hc")
        .to_owned();
    let tab_id = row["tab_id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| format!("{workspace_id}:{handle}"));
    let status = extract_status(row);
    let launch_pending = row["launch_pending"].as_bool().unwrap_or(false);
    let finished = row["state"]
        .as_str()
        .is_some_and(|s| s.eq_ignore_ascii_case("finished"));
    let interactive_ready = row["interactive_ready"]
        .as_bool()
        .unwrap_or(!launch_pending && !finished);
    let revision = row["revision"]
        .as_u64()
        .or_else(|| row["turn"].as_u64())
        .unwrap_or(0);
    let state_change_seq = row["state_change_seq"]
        .as_u64()
        .or_else(|| row["turn"].as_u64())
        .unwrap_or(revision);
    let cwd = row["foreground"]
        .as_object()
        .and_then(|fg| fg.get("cwd"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| row["cwd"].as_str().filter(|s| !s.is_empty()))
        .map(str::to_owned);
    let prefixed = format!("hc:{handle}");
    Ok(Some(Agent {
        terminal_id: prefixed.clone(),
        name: row["name"].as_str().map(str::to_owned),
        agent: effective_provider,
        title: row["title"].as_str().map(str::to_owned),
        agent_status: status,
        workspace_id,
        tab_id,
        pane_id: prefixed,
        cwd,
        revision,
        launch_pending,
        interactive_ready,
        state_change_seq,
        agent_session,
        subagents: None,
        subagents_error: false,
    }))
}

/// Parses `hc ls --json` output into Kite's normalized [`Agent`] list.
///
/// Accepts either the canonical `herdr-core` envelope (`{"terminals":[...]}`) or
/// a flat array so minor `herdr-core` CLI revisions remain compatible.
pub fn parse_hc_list(bytes: &[u8]) -> Result<Vec<Agent>, ApiError> {
    let rows = extract_hc_rows(bytes)?;
    let mut agents = Vec::with_capacity(rows.len());
    for row in &rows {
        if let Some(agent) = parse_hc_row(row)? {
            agents.push(agent);
        }
    }
    Ok(agents)
}

/// Parses `hc read <id> --json` output (supports JSON object or plain text fallback).
pub fn parse_hc_read(bytes: &[u8]) -> Result<String, ApiError> {
    if bytes.is_empty() {
        return Ok(String::new());
    }
    if let Ok(value) = serde_json::from_slice::<Value>(bytes) {
        if let Some(text) = value["read"]["text"]
            .as_str()
            .or_else(|| value["text"].as_str())
            .or_else(|| value["content"].as_str())
            .or_else(|| value["output"].as_str())
        {
            return Ok(text.to_owned());
        }
        if let Some(lines) = value["lines"].as_array() {
            let joined = lines
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("\n");
            return Ok(joined);
        }
        return Err(ApiError::Protocol("missing hc terminal text"));
    }
    Ok(String::from_utf8_lossy(bytes).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn normalizes_real_herdr_core_0_1_23_ls_and_get_shapes() {
        let payload = serde_json::to_vec(&json!({
            "hidden_finished": 0,
            "terminals": [
                {
                    "address": "t1",
                    "agent": "bash",
                    "cwd": "/tmp",
                    "name": "demo_shell",
                    "state": "live",
                    "turn": 0
                },
                {
                    "address": "t2",
                    "agent": "codex",
                    "cwd": "/home/user/Kite",
                    "name": "kite_codex",
                    "state": "live",
                    "status": "blocked",
                    "turn": 7,
                    "labels": {
                        "kite_agent": "codex",
                        "kite_session_id": "thr_abc123"
                    }
                },
                {
                    "address": "t3",
                    "agent": "sh",
                    "cwd": "/home/user/app",
                    "name": "old_claude",
                    "state": "finished",
                    "status": {
                        "app": "claude",
                        "state": "done"
                    },
                    "turn": 12
                },
                {
                    "address": "t4",
                    "agent": "bash",
                    "cwd": "/tmp",
                    "name": "exited_shell",
                    "state": "finished",
                    "turn": 2
                }
            ]
        }))
        .unwrap();
        let agents = parse_hc_list(&payload).unwrap();
        assert_eq!(agents.len(), 4);

        // Plain live shell without OSC 7501 status: agent=None, status="idle" (NOT "live").
        assert_eq!(agents[0].terminal_id, "hc:t1");
        assert_eq!(agents[0].pane_id, "hc:t1");
        assert_eq!(agents[0].agent, None);
        assert_eq!(agents[0].agent_status, "idle");
        assert!(agents[0].interactive_ready);
        assert_eq!(agents[0].revision, 0);
        assert_eq!(agents[0].state_change_seq, 0);

        // Codex terminal with string status, turn counter, and kite labels.
        assert_eq!(agents[1].terminal_id, "hc:t2");
        assert_eq!(agents[1].agent.as_deref(), Some("codex"));
        assert_eq!(agents[1].agent_status, "blocked");
        assert_eq!(agents[1].revision, 7);
        assert_eq!(agents[1].state_change_seq, 7);
        assert_eq!(
            agents[1].agent_session,
            Some(AgentSession {
                source: "hc:codex".into(),
                agent: "codex".into(),
                kind: "id".into(),
                value: "thr_abc123".into(),
            })
        );

        // `hc get`-style object status `{app, state}` on finished terminal.
        assert_eq!(agents[2].terminal_id, "hc:t3");
        assert_eq!(agents[2].agent.as_deref(), Some("claude"));
        assert_eq!(agents[2].agent_status, "done");
        assert!(!agents[2].interactive_ready);
        assert_eq!(agents[2].revision, 12);

        // Plain finished shell without OSC status -> "done" and not interactive_ready.
        assert_eq!(agents[3].terminal_id, "hc:t4");
        assert_eq!(agents[3].agent, None);
        assert_eq!(agents[3].agent_status, "done");
        assert!(!agents[3].interactive_ready);
        assert_eq!(agents[3].revision, 2);
    }

    #[test]
    fn enriches_ls_shell_row_with_hc_get_foreground_labels_and_status() {
        let ls_row = json!({
            "address": "t1",
            "agent": "bash",
            "cwd": "/tmp",
            "name": "kite_codex_1",
            "state": "live",
            "turn": 4
        });
        let get_detail = json!({
            "address": "t1",
            "name": "kite_codex_1",
            "title": "Codex",
            "cwd": "/tmp",
            "pid": 1001,
            "argv": ["/bin/bash"],
            "foreground": {
                "pid": 1002,
                "name": "node",
                "argv": ["node", "/usr/local/bin/claude", "--resume", "sess_42"],
                "cwd": "/home/user/repo"
            },
            "labels": {},
            "state": "live",
            "status": {
                "app": "claude",
                "state": "working"
            },
            "turn": 5
        });
        let merged = merge_terminal_detail(&ls_row, &get_detail);
        let agent = parse_hc_row(&merged).unwrap().unwrap();
        assert_eq!(agent.terminal_id, "hc:t1");
        assert_eq!(agent.agent.as_deref(), Some("claude"));
        assert_eq!(agent.agent_status, "working");
        assert_eq!(agent.cwd.as_deref(), Some("/home/user/repo"));
        assert_eq!(agent.revision, 5);
        assert!(agent.interactive_ready);

        // Foreground-only detection when OSC status and labels are absent.
        let fg_only = merge_terminal_detail(
            &ls_row,
            &json!({
                "address": "t1",
                "foreground": {
                    "pid": 2002,
                    "name": "codex",
                    "argv": ["codex"],
                    "cwd": "/workspace/app"
                },
                "labels": {},
                "status": null
            }),
        );
        let fg_agent = parse_hc_row(&fg_only).unwrap().unwrap();
        assert_eq!(fg_agent.agent.as_deref(), Some("codex"));
        assert_eq!(fg_agent.agent_status, "idle");
        assert_eq!(fg_agent.cwd.as_deref(), Some("/workspace/app"));

        assert!(is_not_found_response(&kite_ssh::ExecOutput {
            stdout: br#"{"error":{"kind":"not_found"}}"#.to_vec(),
            stderr: Vec::new(),
            exit_status: Some(3),
        }));
    }

    #[test]
    fn formats_hc_cli_args_with_clap_end_of_options_separator() {
        assert_eq!(format_get_args("t1"), "get 't1' --json");
        assert_eq!(format_read_args("t1"), "read --json -- 't1'");
        assert_eq!(
            format_send_args("t1", "- leading dash"),
            "send --json 't1' -- '- leading dash'"
        );
        assert_eq!(
            format_keys_args("t1", &["Ctrl+C".into(), "Enter".into()]),
            "keys --json 't1' -- 'Ctrl+C' 'Enter'"
        );
    }

    #[test]
    fn accepts_flat_terminal_arrays_and_rejects_bad_handles() {
        let flat = serde_json::to_vec(&json!([
            {"address": "t9", "agent": "codex", "status": "running", "turn": 3}
        ]))
        .unwrap();
        let agents = parse_hc_list(&flat).unwrap();
        assert_eq!(agents.len(), 1);
        assert_eq!(agents[0].terminal_id, "hc:t9");
        assert_eq!(agents[0].agent_status, "working");
        assert_eq!(agents[0].revision, 3);

        let bad = serde_json::to_vec(&json!([
            {"address": "t1; rm -rf /", "agent": "codex"}
        ]))
        .unwrap();
        assert!(parse_hc_list(&bad).is_err());
        assert_eq!(normalize_handle("hc:t1").unwrap(), "t1");
        assert!(normalize_handle("t1\nfoo").is_err());
        assert!(normalize_handle("--help").is_err());
        assert!(normalize_handle("-f").is_err());
        assert!(normalize_handle("hc:--version").is_err());
        assert!(normalize_handle("hc:-x").is_err());

        assert!(validate_keys(&["Enter".into(), "Ctrl+C".into()]).is_ok());
        assert!(validate_keys(&["-f".into()]).is_err());
        assert!(validate_keys(&["--all".into()]).is_err());
        assert!(validate_keys(&[]).is_err());

        assert!(validate_prompt("hello world\n").is_ok());
        assert!(validate_prompt("- leading dash").is_ok());
        assert!(validate_prompt("hello\0world").is_err());
        assert!(validate_prompt(&"a".repeat(MAX_PROMPT_BYTES + 1)).is_err());
    }

    #[test]
    fn parses_hc_read_json_and_plain_text() {
        assert_eq!(
            parse_hc_read(br#"{"complete":true,"how":"screen","text":"Proceed?\n1. Yes\n2. No"}"#)
                .unwrap(),
            "Proceed?\n1. Yes\n2. No"
        );
        assert_eq!(
            parse_hc_read(br#"{"lines":["line 1","line 2"]}"#).unwrap(),
            "line 1\nline 2"
        );
        assert_eq!(parse_hc_read(b"plain output").unwrap(), "plain output");
        assert!(parse_hc_read(br#"{"unexpected":true}"#).is_err());
    }
}
