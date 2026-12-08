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

/// Client speaking the `hc` (`herdr-core`) CLI over SSH exec channels.
pub struct HcClient {
    session: Arc<Session>,
    hc_path: String,
}

impl HcClient {
    pub fn new(session: Arc<Session>, hc_path: &str) -> Self {
        Self {
            session,
            hc_path: hc_path.to_owned(),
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
                details: bounded_stderr(&output.stderr),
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
        let output = self.exec_hc("list --json", &[]).await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_list_failed".into(),
                details: bounded_stderr(&output.stderr),
            });
        }
        parse_hc_list(&output.stdout)
    }

    pub async fn read_agent(&self, target: &str) -> Result<String, ApiError> {
        let handle = normalize_handle(target)?;
        let output = self
            .exec_hc(&format!("read {} --json", shell_quote(handle)), &[])
            .await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_read_failed".into(),
                details: bounded_stderr(&output.stderr),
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
        let output = self
            .exec_hc(
                &format!("send {} {}", shell_quote(handle), shell_quote(text)),
                &[],
            )
            .await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_send_failed".into(),
                details: bounded_stderr(&output.stderr),
            });
        }
        Ok(())
    }

    pub async fn send_keys(&self, target: &str, keys: &[String]) -> Result<(), ApiError> {
        let handle = normalize_handle(target)?;
        validate_keys(keys)?;
        let quoted: Vec<String> = keys.iter().map(|key| shell_quote(key)).collect();
        let output = self
            .exec_hc(
                &format!("keys {} {}", shell_quote(handle), quoted.join(" ")),
                &[],
            )
            .await?;
        if output.exit_status != Some(0) {
            return Err(ApiError::Remote {
                code: "hc_keys_failed".into(),
                details: bounded_stderr(&output.stderr),
            });
        }
        Ok(())
    }
}

fn bounded_stderr(stderr: &[u8]) -> String {
    String::from_utf8_lossy(stderr)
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
        "done" | "exited" | "completed" | "stopped" => "done".into(),
        "failed" | "error" | "crashed" => "failed".into(),
        "idle" | "ready" | "" => "idle".into(),
        other => other.chars().take(32).collect(),
    }
}

fn detect_provider(item: &Value) -> Option<String> {
    for key in ["agent", "provider", "program", "kind"] {
        if let Some(value) = item[key].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            let lower = value.to_ascii_lowercase();
            if let Some(known) = known_provider(&lower) {
                return Some(known.into());
            }
            if key == "agent" || key == "provider" {
                return Some(lower);
            }
        }
    }
    if let Some(cmd) = item["command"].as_str() {
        let lower = cmd.to_ascii_lowercase();
        if let Some(known) = known_provider(&lower) {
            return Some(known.into());
        }
    }
    if let Some(parts) = item["command"].as_array() {
        for part in parts.iter().take(2) {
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

/// Parses `hc list --json` output into Kite's normalized [`Agent`] list.
///
/// Accepts either a top-level JSON array or an object with a `terminals` /
/// `agents` / `items` array so minor `herdr-core` CLI envelope revisions remain
/// compatible.
pub fn parse_hc_list(bytes: &[u8]) -> Result<Vec<Agent>, ApiError> {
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
    let mut agents = Vec::with_capacity(rows.len());
    for row in rows {
        let Some(raw_id) = row["id"]
            .as_str()
            .or_else(|| row["terminal_id"].as_str())
            .or_else(|| row["address"].as_str())
            .filter(|s| !s.is_empty())
        else {
            continue;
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
        let status = normalize_status(
            row["agent_status"]
                .as_str()
                .or_else(|| row["program_status"].as_str())
                .or_else(|| row["status"].as_str())
                .or_else(|| row["state"].as_str()),
        );
        let launch_pending = row["launch_pending"].as_bool().unwrap_or(false);
        let interactive_ready = row["interactive_ready"]
            .as_bool()
            .unwrap_or(!launch_pending);
        let revision = row["revision"].as_u64().unwrap_or(1);
        let state_change_seq = row["state_change_seq"].as_u64().unwrap_or(revision);
        let prefixed = format!("hc:{handle}");
        agents.push(Agent {
            terminal_id: prefixed.clone(),
            name: row["name"].as_str().map(str::to_owned),
            agent: effective_provider,
            title: row["title"].as_str().map(str::to_owned),
            agent_status: status,
            workspace_id,
            tab_id,
            pane_id: prefixed,
            cwd: row["cwd"].as_str().map(str::to_owned),
            revision,
            launch_pending,
            interactive_ready,
            state_change_seq,
            agent_session,
            subagents: None,
            subagents_error: false,
        });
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
    fn normalizes_herdr_core_t1_terminals_to_agent_dtos() {
        let payload = serde_json::to_vec(&json!({
            "terminals": [
                {
                    "id": "t1",
                    "name": "kite-codex",
                    "program": "codex",
                    "title": "Refactor control room",
                    "program_status": "idle",
                    "session": "default",
                    "cwd": "/home/user/Kite",
                    "thread_id": "thr_abc123",
                    "revision": 7
                },
                {
                    "id": "t2",
                    "command": ["/usr/local/bin/claude", "--resume", "sess-9"],
                    "status": "waiting",
                    "cwd": "/home/user/app",
                    "agent_session": {
                        "agent": "claude",
                        "kind": "id",
                        "value": "sess-9"
                    }
                }
            ]
        }))
        .unwrap();
        let agents = parse_hc_list(&payload).unwrap();
        assert_eq!(agents.len(), 2);

        assert_eq!(agents[0].terminal_id, "hc:t1");
        assert_eq!(agents[0].pane_id, "hc:t1");
        assert_eq!(agents[0].workspace_id, "default");
        assert_eq!(agents[0].tab_id, "default:t1");
        assert_eq!(agents[0].agent.as_deref(), Some("codex"));
        assert_eq!(agents[0].agent_status, "idle");
        assert!(agents[0].interactive_ready);
        assert_eq!(
            agents[0].agent_session,
            Some(AgentSession {
                source: "hc:codex".into(),
                agent: "codex".into(),
                kind: "id".into(),
                value: "thr_abc123".into(),
            })
        );

        assert_eq!(agents[1].terminal_id, "hc:t2");
        assert_eq!(agents[1].pane_id, "hc:t2");
        assert_eq!(agents[1].agent.as_deref(), Some("claude"));
        assert_eq!(agents[1].agent_status, "blocked");
        assert_eq!(
            agents[1].agent_session,
            Some(AgentSession {
                source: "hc:claude".into(),
                agent: "claude".into(),
                kind: "id".into(),
                value: "sess-9".into(),
            })
        );
    }

    #[test]
    fn accepts_flat_terminal_arrays_and_rejects_bad_handles() {
        let flat = serde_json::to_vec(&json!([
            {"id": "t9", "program": "codex", "status": "running"}
        ]))
        .unwrap();
        let agents = parse_hc_list(&flat).unwrap();
        assert_eq!(agents.len(), 1);
        assert_eq!(agents[0].terminal_id, "hc:t9");
        assert_eq!(agents[0].agent_status, "working");

        let bad = serde_json::to_vec(&json!([
            {"id": "t1; rm -rf /", "program": "codex"}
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
        assert!(validate_prompt("hello\0world").is_err());
        assert!(validate_prompt(&"a".repeat(MAX_PROMPT_BYTES + 1)).is_err());
    }

    #[test]
    fn parses_hc_read_json_and_plain_text() {
        assert_eq!(
            parse_hc_read(br#"{"text":"Proceed?\n1. Yes\n2. No"}"#).unwrap(),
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
