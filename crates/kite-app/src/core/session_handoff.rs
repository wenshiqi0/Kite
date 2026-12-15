//! Read-only session context brief capture and cross-host/cross-provider handoff types.
//! Never auto-replays prompts on transient disconnect; draft-first (`send_immediately = false`)
//! never sends a turn.
use super::*;
use serde::Deserialize;

pub const MAX_SESSION_HANDOFF_BRIEF_BYTES: usize = 64 * 1024;
pub const MAX_SESSION_HANDOFF_PROMPT_BYTES: usize = 32 * 1024;
const MAX_TITLE_CHARS: usize = 256;
const MAX_GIT_STATUS_CHARS: usize = 4 * 1024;
const MAX_GIT_DIFF_STAT_CHARS: usize = 8 * 1024;
const MAX_RECENT_SUMMARY_CHARS: usize = 16 * 1024;
const MAX_SUGGESTED_PROMPT_CHARS: usize = 32 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionHandoffBrief {
    pub source_host_id: String,
    pub source_host_label: String,
    pub source_session_id: String,
    pub source_provider: String,
    pub title: String,
    pub cwd: Option<String>,
    pub git_workspace: Option<GitWorkspace>,
    pub git_status_summary: Option<String>,
    pub git_diff_stat: Option<String>,
    pub recent_summary: String,
    pub suggested_prompt: String,
    pub captured_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExecuteSessionHandoffRequest {
    pub source_host_id: String,
    pub source_session_id: String,
    pub target_host_id: String,
    pub target_provider: String,
    pub target_cwd: Option<String>,
    pub title: Option<String>,
    pub prompt: String,
    pub send_immediately: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionHandoffResult {
    pub host_id: String,
    pub session_id: String,
    pub initial_draft: String,
    pub sent: bool,
}

#[derive(Deserialize)]
struct WireSessionHandoffBrief {
    session_id: String,
    #[serde(default)]
    title: String,
    provider: String,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default)]
    git_workspace: Option<GitWorkspace>,
    #[serde(default)]
    git_status_summary: Option<String>,
    #[serde(default)]
    git_diff_stat: Option<String>,
    #[serde(default)]
    recent_summary: String,
    #[serde(default)]
    suggested_prompt: String,
    captured_ms: i64,
}

pub(super) fn valid_identifier(value: &str) -> bool {
    !value.is_empty() && value.len() <= 128 && !value.chars().any(char::is_control)
}

pub(super) fn sanitize_single_line(raw: &str, max_chars: usize) -> String {
    raw.chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .collect::<String>()
        .trim()
        .chars()
        .take(max_chars)
        .collect()
}

fn sanitize_multiline(raw: &str, max_chars: usize) -> String {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let cleaned: String = normalized
        .chars()
        .filter(|ch| !ch.is_control() || matches!(ch, '\n' | '\t'))
        .collect();
    cleaned.trim().chars().take(max_chars).collect()
}

fn sanitize_optional_multiline(raw: Option<String>, max_chars: usize) -> Option<String> {
    raw.map(|text| sanitize_multiline(&text, max_chars))
        .filter(|text| !text.is_empty())
}

pub(crate) fn parse_session_handoff_brief(
    source_host_id: String,
    source_host_label: String,
    expected_session_id: &str,
    bytes: &[u8],
) -> Result<SessionHandoffBrief, AppError> {
    if bytes.is_empty() || bytes.len() > MAX_SESSION_HANDOFF_BRIEF_BYTES {
        return Err(AppError::State("invalid session handoff brief size".into()));
    }
    let wire: WireSessionHandoffBrief = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid session handoff brief response".into()))?;
    if wire.captured_ms < 0 {
        return Err(AppError::State(
            "invalid session handoff brief timestamp".into(),
        ));
    }
    if !valid_identifier(&wire.session_id) || wire.session_id != expected_session_id {
        return Err(AppError::State(
            "session handoff brief identity mismatch".into(),
        ));
    }
    if !providers::registered(&wire.provider) {
        return Err(AppError::State(
            "invalid session handoff brief provider".into(),
        ));
    }
    let cwd = match wire.cwd {
        Some(raw) if !raw.trim().is_empty() => {
            let trimmed = raw.trim();
            if !worktrees::valid_abs_path(trimmed) {
                return Err(AppError::State("invalid session handoff brief cwd".into()));
            }
            Some(trimmed.to_owned())
        }
        _ => None,
    };
    let git_workspace = wire
        .git_workspace
        .and_then(worktrees::sanitize_git_workspace);
    Ok(SessionHandoffBrief {
        source_host_id,
        source_host_label,
        source_session_id: wire.session_id,
        source_provider: wire.provider,
        title: sanitize_single_line(&wire.title, MAX_TITLE_CHARS),
        cwd,
        git_workspace,
        git_status_summary: sanitize_optional_multiline(
            wire.git_status_summary,
            MAX_GIT_STATUS_CHARS,
        ),
        git_diff_stat: sanitize_optional_multiline(wire.git_diff_stat, MAX_GIT_DIFF_STAT_CHARS),
        recent_summary: sanitize_multiline(&wire.recent_summary, MAX_RECENT_SUMMARY_CHARS),
        suggested_prompt: sanitize_multiline(&wire.suggested_prompt, MAX_SUGGESTED_PROMPT_CHARS),
        captured_ms: wire.captured_ms,
    })
}

pub(super) fn validate_execute_request(
    request: &ExecuteSessionHandoffRequest,
) -> Result<(Option<String>, Option<String>), AppError> {
    if !valid_identifier(&request.source_host_id)
        || !valid_identifier(&request.source_session_id)
        || !valid_identifier(&request.target_host_id)
        || !providers::registered(&request.target_provider)
    {
        return Err(AppError::State(
            "invalid session handoff target parameters".into(),
        ));
    }
    if request.prompt.len() > MAX_SESSION_HANDOFF_PROMPT_BYTES {
        return Err(AppError::State("session handoff prompt too large".into()));
    }
    if request.send_immediately && request.prompt.trim().is_empty() {
        return Err(AppError::State(
            "handoff prompt cannot be empty when sending immediately".into(),
        ));
    }
    let target_cwd = match request.target_cwd.as_deref() {
        Some(raw) if !raw.trim().is_empty() => {
            let trimmed = raw.trim();
            if !worktrees::valid_abs_path(trimmed) {
                return Err(AppError::State("invalid session handoff target cwd".into()));
            }
            Some(trimmed.to_owned())
        }
        _ => None,
    };
    let title = match request.title.as_deref() {
        Some(raw) if !raw.trim().is_empty() => {
            let trimmed = raw.trim();
            if trimmed.len() > 512 || trimmed.chars().any(char::is_control) {
                return Err(AppError::State(
                    "invalid session handoff target title".into(),
                ));
            }
            Some(trimmed.to_owned())
        }
        _ => None,
    };
    Ok((target_cwd, title))
}

impl AppCore {
    pub async fn prepare_session_handoff(
        self: &Arc<Self>,
        host_id: String,
        session_id: String,
    ) -> Result<SessionHandoffBrief, AppError> {
        let core = self.clone();
        dispatch(async move {
            if !valid_identifier(&session_id) {
                return Err(AppError::State("invalid session handoff session id".into()));
            }
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "session handoff belongs to another host".into(),
                ));
            }
            let command = format!(
                "\"$HOME/.local/bin/kite-node\" session-handoff-brief --session {} --terminal-path {}",
                composer::quote(&session_id),
                composer::quote(connection.terminal_path_arg()),
            );
            let output =
                tokio::time::timeout(Duration::from_secs(30), connection.ssh.exec(&command, &[]))
                    .await
                    .map_err(|_| AppError::State("session handoff brief timed out".into()))??;
            if output.exit_status != Some(0) {
                let details = String::from_utf8_lossy(&output.stderr);
                let details = details.trim();
                return Err(AppError::State(if details.is_empty() {
                    "session handoff unavailable; check matching host version".into()
                } else {
                    details.chars().take(512).collect()
                }));
            }
            let host_label = core.host_label(&host_id);
            parse_session_handoff_brief(host_id, host_label, &session_id, &output.stdout)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_full_and_minimal_session_handoff_briefs_and_sanitizes_control_chars() {
        let full = serde_json::to_vec(&json!({
            "session_id": "sess-1",
            "title": "  Fix auth\u{0007} race\n",
            "provider": "codex",
            "cwd": "/home/user/Kite",
            "git_workspace": {
                "repo_name": "Kite",
                "repo_root": "/home/user/Kite",
                "branch": "feat/wave3",
                "linked": true,
                "write_locked": false
            },
            "git_status_summary": " M crates/kite-app/src/core.rs\r\n?? notes.txt\u{0000}",
            "git_diff_stat": " 1 file changed, 12 insertions(+)\r\n",
            "recent_summary": "User: fix handoff\r\nAssistant: patched parser\u{001b}",
            "suggested_prompt": "Continue fixing handoff tests\r\n\t- verify edge cases",
            "captured_ms": 1733640000000i64
        }))
        .unwrap();
        let brief =
            parse_session_handoff_brief("h1".into(), "wen-h255".into(), "sess-1", &full).unwrap();
        assert_eq!(brief.source_host_id, "h1");
        assert_eq!(brief.source_host_label, "wen-h255");
        assert_eq!(brief.source_session_id, "sess-1");
        assert_eq!(brief.source_provider, "codex");
        assert_eq!(brief.title, "Fix auth  race");
        assert_eq!(brief.cwd.as_deref(), Some("/home/user/Kite"));
        assert_eq!(
            brief.git_workspace.as_ref().map(|w| w.branch.as_str()),
            Some("feat/wave3")
        );
        assert_eq!(
            brief.git_status_summary.as_deref(),
            Some("M crates/kite-app/src/core.rs\n?? notes.txt")
        );
        assert_eq!(
            brief.git_diff_stat.as_deref(),
            Some("1 file changed, 12 insertions(+)")
        );
        assert_eq!(
            brief.recent_summary,
            "User: fix handoff\nAssistant: patched parser"
        );
        assert_eq!(
            brief.suggested_prompt,
            "Continue fixing handoff tests\n\t- verify edge cases"
        );
        assert_eq!(brief.captured_ms, 1733640000000);

        let minimal = serde_json::to_vec(&json!({
            "session_id": "sess-2",
            "title": "",
            "provider": "claude",
            "cwd": null,
            "git_workspace": null,
            "git_status_summary": null,
            "git_diff_stat": "   ",
            "recent_summary": "",
            "suggested_prompt": "Resume work",
            "captured_ms": 0
        }))
        .unwrap();
        let brief = parse_session_handoff_brief("h2".into(), "wen-mini".into(), "sess-2", &minimal)
            .unwrap();
        assert!(brief.cwd.is_none());
        assert!(brief.git_workspace.is_none());
        assert!(brief.git_status_summary.is_none());
        assert!(brief.git_diff_stat.is_none());
        assert_eq!(brief.suggested_prompt, "Resume work");
    }

    #[test]
    fn rejects_oversized_mismatched_invalid_cwd_and_unknown_provider_briefs() {
        let oversized = vec![b' '; MAX_SESSION_HANDOFF_BRIEF_BYTES + 1];
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", &oversized).is_err());
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", b"").is_err());

        let mismatch = serde_json::to_vec(&json!({
            "session_id": "other-session",
            "title": "X",
            "provider": "codex",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", &mismatch).is_err());

        let bad_provider = serde_json::to_vec(&json!({
            "session_id": "s1",
            "title": "X",
            "provider": "evil-shell",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", &bad_provider).is_err());

        let bad_cwd = serde_json::to_vec(&json!({
            "session_id": "s1",
            "title": "X",
            "provider": "codex",
            "cwd": "relative/../path",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", &bad_cwd).is_err());

        let neg_ts = serde_json::to_vec(&json!({
            "session_id": "s1",
            "title": "X",
            "provider": "codex",
            "captured_ms": -1
        }))
        .unwrap();
        assert!(parse_session_handoff_brief("h".into(), "l".into(), "s1", &neg_ts).is_err());
    }

    #[test]
    fn validate_execute_request_enforces_bounds_and_immediate_send_prompt() {
        let base = ExecuteSessionHandoffRequest {
            source_host_id: "h1".into(),
            source_session_id: "s1".into(),
            target_host_id: "h2".into(),
            target_provider: "claude".into(),
            target_cwd: Some("/home/user/repo".into()),
            title: Some("Follow up".into()),
            prompt: "Please continue".into(),
            send_immediately: false,
        };
        assert_eq!(
            validate_execute_request(&base).unwrap(),
            (Some("/home/user/repo".into()), Some("Follow up".into()))
        );

        let mut empty_immediate = base.clone();
        empty_immediate.prompt = "   ".into();
        empty_immediate.send_immediately = true;
        assert!(validate_execute_request(&empty_immediate).is_err());

        // Draft-only handoff permits empty prompt.
        let mut empty_draft = empty_immediate.clone();
        empty_draft.send_immediately = false;
        assert!(validate_execute_request(&empty_draft).is_ok());

        let mut bad_cwd = base.clone();
        bad_cwd.target_cwd = Some("../escape".into());
        assert!(validate_execute_request(&bad_cwd).is_err());

        let mut bad_provider = base.clone();
        bad_provider.target_provider = "unknown".into();
        assert!(validate_execute_request(&bad_provider).is_err());

        let mut pi_target = base;
        pi_target.target_provider = "pi".into();
        assert!(validate_execute_request(&pi_target).is_ok());

        let pi_brief = serde_json::to_vec(&json!({
            "session_id": "s-pi",
            "title": "Pi task",
            "provider": "pi",
            "captured_ms": 10
        }))
        .unwrap();
        let parsed =
            parse_session_handoff_brief("h1".into(), "wen-t10".into(), "s-pi", &pi_brief).unwrap();
        assert_eq!(parsed.source_provider, "pi");
    }
}
