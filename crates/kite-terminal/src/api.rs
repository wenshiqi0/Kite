//! Kite Node terminal bridge, over exec channels of an existing SSH connection.

use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use std::time::Duration;

use kite_ssh::{Session, SshError};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};

const DEADLINE: Duration = Duration::from_secs(15);
const MAX_PROMPT_BYTES: usize = 65536;
const MAX_RESPONSE: u64 = 2 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Agent {
    pub terminal_id: String,
    pub name: Option<String>,
    pub agent: Option<String>,
    pub title: Option<String>,
    pub agent_status: String,
    pub workspace_id: String,
    pub tab_id: String,
    pub pane_id: String,
    pub cwd: Option<String>,
    pub revision: u64,
    #[serde(default)]
    pub launch_pending: bool,
    #[serde(default)]
    pub interactive_ready: bool,
    #[serde(default)]
    pub state_change_seq: u64,
    pub agent_session: Option<AgentSession>,
    #[serde(default)]
    pub subagents: Option<Vec<Subagent>>,
    #[serde(default)]
    pub subagents_error: bool,
}

/// Provider thread identities stay separate from terminal/pane identities.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct Subagent {
    pub id: String,
    pub parent_id: String,
    pub name: String,
    pub task: String,
    pub runtime_status: String,
    pub active_flags: Vec<String>,
    pub last_outcome: Option<String>,
    pub updated_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(from = "SavedAgentSession")]
pub struct AgentSession {
    pub source: String,
    pub agent: String,
    pub kind: String,
    pub value: String,
}

// The client can load cached conversations before reconnecting to the host.
#[derive(Deserialize)]
struct SavedAgentSession {
    source: String,
    agent: String,
    kind: String,
    value: String,
}

impl From<SavedAgentSession> for AgentSession {
    fn from(saved: SavedAgentSession) -> Self {
        let SavedAgentSession {
            mut source,
            agent,
            kind,
            value,
        } = saved;
        if kind == "id"
            && matches!(agent.as_str(), "codex" | "claude")
            && (source.strip_prefix("herdr:") == Some(agent.as_str())
                || source.strip_prefix("hc:") == Some(agent.as_str()))
        {
            source = format!("kite:{agent}");
        }
        Self {
            source,
            agent,
            kind,
            value,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ApiError {
    #[error(transparent)]
    Ssh(#[from] SshError),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("terminal request timed out")]
    Timeout,
    #[error("terminal API returned {code}: {details}")]
    Remote { code: String, details: String },
    #[error("unexpected terminal API response: {0}")]
    Protocol(&'static str),
}

pub struct Api {
    session: Arc<Session>,
    command: String,
    sequence: AtomicU64,
}

impl Api {
    pub fn new(session: Arc<Session>, terminal_path: &str) -> Self {
        let quoted = format!("'{}'", terminal_path.replace('\'', "'\\''"));
        Self {
            session,
            command: format!(
                "\"$HOME/.local/bin/kite-node\" terminal-api --terminal-path {quoted}"
            ),
            sequence: AtomicU64::new(1),
        }
    }

    pub async fn request(&self, method: &str, params: Value) -> Result<Value, ApiError> {
        let id = format!("kite-{}", self.sequence.fetch_add(1, Ordering::Relaxed));
        let request = json!({"id": id, "method": method, "params": params});
        let mut bytes = serde_json::to_vec(&request)?;
        if bytes.len() as u64 >= MAX_RESPONSE {
            return Err(ApiError::Protocol("request too large"));
        }
        bytes.push(b'\n');
        tokio::time::timeout(DEADLINE, async {
            // The server handles one RPC per API socket. Reuse SSH, not an expired bridge.
            let mut stream = self.session.open_command(&self.command).await?;
            stream.write_all(&bytes).await?;
            stream.flush().await?;
            let result = read_response(&mut stream, &id).await;
            let _ = stream.shutdown().await;
            result
        })
        .await
        .map_err(|_| ApiError::Timeout)?
    }

    pub async fn agents(&self) -> Result<Vec<Agent>, ApiError> {
        let value = self.request("agent.list", json!({})).await?;
        if value["type"] != "agent_list" {
            return Err(ApiError::Protocol("expected agent_list"));
        }
        Ok(serde_json::from_value(value["agents"].clone())?)
    }

    pub async fn create_workspace(
        &self,
        label: &str,
        cwd: Option<&str>,
    ) -> Result<(String, String), ApiError> {
        let value = self
            .request(
                "workspace.create",
                json!({"label":label,"cwd":cwd,"focus":false}),
            )
            .await?;
        let workspace = value["workspace"]["workspace_id"]
            .as_str()
            .ok_or(ApiError::Protocol("missing created workspace"))?;
        let pane = value["root_pane"]["pane_id"]
            .as_str()
            .ok_or(ApiError::Protocol("missing created pane"))?;
        Ok((workspace.into(), pane.into()))
    }

    pub async fn start_agent(
        &self,
        pane: &str,
        name: &str,
        provider: &str,
        args: &[String],
    ) -> Result<Agent, ApiError> {
        let value = self
            .request(
                "agent.start",
                json!({"pane_id":pane,"name":name,"kind":provider,"args":args}),
            )
            .await?;
        if value["type"] != "agent_started" {
            return Err(ApiError::Protocol("expected agent_started"));
        }
        Ok(serde_json::from_value(value["agent"].clone())?)
    }

    pub async fn read_agent(&self, target: &str) -> Result<String, ApiError> {
        let target = format!("hc:{}", crate::normalize_handle(target)?);
        let value = self.request("agent.read", json!({"target":target})).await?;
        value["read"]["text"]
            .as_str()
            .map(str::to_owned)
            .ok_or(ApiError::Protocol("missing pane text"))
    }

    pub async fn prompt_agent(&self, target: &str, text: &str) -> Result<(), ApiError> {
        let target = format!("hc:{}", crate::normalize_handle(target)?);
        validate_prompt(text)?;
        self.request("agent.prompt", json!({"target":target,"text":text}))
            .await?;
        Ok(())
    }

    pub async fn send_keys(&self, target: &str, keys: &[String]) -> Result<(), ApiError> {
        let target = format!("hc:{}", crate::normalize_handle(target)?);
        validate_keys(keys)?;
        self.request("agent.send_keys", json!({"target":target,"keys":keys}))
            .await?;
        Ok(())
    }

    pub async fn process_info(&self, pane_id: &str) -> Result<Value, ApiError> {
        self.request("pane.process_info", json!({"pane_id":pane_id}))
            .await
    }
}

/// Active terminal backend client for a connected host.
///
#[derive(Clone)]
pub enum TerminalClient {
    HerdrCore(Arc<Api>),
    None,
}

impl TerminalClient {
    pub fn kind(&self) -> crate::TerminalBackendKind {
        match self {
            Self::HerdrCore(_) => crate::TerminalBackendKind::HerdrCore,
            Self::None => crate::TerminalBackendKind::None,
        }
    }

    pub fn api(&self) -> Option<&Arc<Api>> {
        match self {
            Self::HerdrCore(api) => Some(api),
            Self::None => None,
        }
    }

    pub async fn agents(&self) -> Result<Vec<Agent>, ApiError> {
        match self {
            Self::HerdrCore(api) => api.agents().await,
            Self::None => Ok(Vec::new()),
        }
    }

    pub async fn read_agent(&self, target: &str) -> Result<String, ApiError> {
        match self {
            Self::HerdrCore(api) => api.read_agent(target).await,
            Self::None => Err(ApiError::Remote {
                code: "terminal_backend_unavailable".into(),
                details: "host connected without a terminal".into(),
            }),
        }
    }

    pub async fn prompt_agent(&self, target: &str, text: &str) -> Result<(), ApiError> {
        match self {
            Self::HerdrCore(api) => api.prompt_agent(target, text).await,
            Self::None => Err(ApiError::Remote {
                code: "terminal_backend_unavailable".into(),
                details: "terminal prompting requires Herdr Core".into(),
            }),
        }
    }

    pub async fn send_keys(&self, target: &str, keys: &[String]) -> Result<(), ApiError> {
        match self {
            Self::HerdrCore(api) => api.send_keys(target, keys).await,
            Self::None => Err(ApiError::Remote {
                code: "terminal_backend_unavailable".into(),
                details: "terminal key input requires Herdr Core".into(),
            }),
        }
    }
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

async fn read_response(reader: impl AsyncRead + Unpin, id: &str) -> Result<Value, ApiError> {
    let mut reader = BufReader::new(reader.take(MAX_RESPONSE + 1));
    let mut bytes = Vec::new();
    reader.read_until(b'\n', &mut bytes).await?;
    if bytes.len() as u64 > MAX_RESPONSE || bytes.last() != Some(&b'\n') {
        return Err(ApiError::Protocol("oversized or incomplete response"));
    }
    let value: Value = serde_json::from_slice(&bytes)?;
    if value["id"].as_str() != Some(id) {
        return Err(ApiError::Protocol("response ID mismatch"));
    }
    if let Some(error) = value.get("error") {
        return Err(ApiError::Remote {
            code: error["code"].as_str().unwrap_or("unknown").into(),
            details: error["message"].as_str().unwrap_or_default().into(),
        });
    }
    value
        .get("result")
        .cloned()
        .ok_or(ApiError::Protocol("missing result"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn decodes_real_envelope_shape_and_rejects_wrong_correlation() {
        let bytes = b"{\"id\":\"kite-1\",\"result\":{\"type\":\"pong\",\"version\":\"0.1.23\",\"protocol\":1}}\n";
        assert_eq!(
            read_response(&bytes[..], "kite-1").await.unwrap()["version"],
            "0.1.23"
        );
        assert!(matches!(
            read_response(&bytes[..], "kite-2").await,
            Err(ApiError::Protocol("response ID mismatch"))
        ));
    }

    #[tokio::test]
    async fn remote_errors_are_not_mistaken_for_empty_agent_lists() {
        let bytes = b"{\"id\":\"1\",\"error\":{\"code\":\"not_found\",\"message\":\"no agent\"}}\n";
        assert!(
            matches!(read_response(&bytes[..], "1").await, Err(ApiError::Remote { code, .. }) if code == "not_found")
        );
    }

    #[tokio::test]
    async fn rejects_unterminated_and_oversized_messages() {
        assert!(read_response(&b"{}"[..], "1").await.is_err());
        let bytes = vec![b'x'; (MAX_RESPONSE + 1) as usize];
        assert!(read_response(&bytes[..], "1").await.is_err());
    }
}
