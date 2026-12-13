//! Project-level Git worktree inventory and lifecycle commands over SSH.
use super::*;
use kite_agent::sessions::GitWorkspace;
use serde::{Deserialize, Serialize};

const MAX_WORKTREES_LIST_BYTES: usize = 1024 * 1024;
const MAX_WORKTREES_REQUEST_BYTES: usize = 16 * 1024;
const MAX_WORKTREES_RESPONSE_BYTES: usize = 256 * 1024;
const MAX_WORKTREES_ROOTS: usize = 64;
const MAX_WORKTREES_REPOS: usize = 256;
const MAX_WORKTREES_PER_REPO: usize = 256;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Worktree {
    pub path: String,
    pub branch: String,
    #[serde(default)]
    pub head_sha: String,
    #[serde(default)]
    pub linked: bool,
    #[serde(default)]
    pub dirty: bool,
    #[serde(default)]
    pub active_session_ids: Vec<String>,
    #[serde(default)]
    pub write_locked_by: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeRepo {
    pub repo_root: String,
    pub repo_name: String,
    #[serde(default)]
    pub worktrees: Vec<Worktree>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorktreeInventory {
    pub host_id: String,
    #[serde(default)]
    pub roots: Vec<String>,
    #[serde(default)]
    pub repos: Vec<WorktreeRepo>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateWorktreeRequest {
    pub repo_root: String,
    pub branch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_ref: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default)]
    pub create_branch: bool,
}

#[derive(Deserialize)]
struct WireWorktreeList {
    #[serde(default)]
    roots: Vec<String>,
    #[serde(default)]
    repos: Vec<WorktreeRepo>,
}

#[derive(Deserialize)]
struct WireCreateWorktreeResponse {
    worktree: Worktree,
}

#[derive(Deserialize)]
struct WireRemoveWorktreeResponse {
    removed: bool,
    path: String,
}

pub(super) fn valid_abs_path(path: &str) -> bool {
    path.starts_with('/')
        && path.len() <= 4096
        && !path.chars().any(char::is_control)
        && !path.split('/').any(|segment| segment == "..")
}

fn valid_git_ref(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 255
        && !value.starts_with('-')
        && !value.starts_with('/')
        && !value.ends_with('/')
        && !value.ends_with('.')
        && !value.contains("..")
        && !value.contains("//")
        && !value.contains("@{")
        && !value.chars().any(|ch| {
            ch.is_control()
                || ch.is_whitespace()
                || matches!(ch, '~' | '^' | ':' | '?' | '*' | '[' | '\\')
        })
}

pub(super) fn sanitize_git_workspace(raw: GitWorkspace) -> Option<GitWorkspace> {
    let repo_root = raw.repo_root.trim();
    let repo_name = raw.repo_name.trim();
    let branch = raw.branch.trim();
    if !valid_abs_path(repo_root)
        || repo_name.is_empty()
        || repo_name.len() > 256
        || repo_name.chars().any(char::is_control)
        || branch.is_empty()
        || branch.len() > 255
        || branch.chars().any(char::is_control)
    {
        return None;
    }
    Some(GitWorkspace {
        repo_name: repo_name.to_owned(),
        repo_root: repo_root.to_owned(),
        branch: branch.to_owned(),
        linked: raw.linked,
        write_locked: raw.write_locked,
    })
}

fn validate_worktree(worktree: &Worktree) -> Result<(), AppError> {
    if !valid_abs_path(&worktree.path)
        || worktree.branch.len() > 255
        || worktree.branch.chars().any(char::is_control)
        || worktree.head_sha.len() > 64
        || worktree.head_sha.chars().any(char::is_control)
        || worktree.active_session_ids.len() > 256
        || worktree
            .active_session_ids
            .iter()
            .any(|id| id.is_empty() || id.len() > 128 || id.chars().any(char::is_control))
        || worktree
            .write_locked_by
            .as_ref()
            .is_some_and(|id| id.is_empty() || id.len() > 128 || id.chars().any(char::is_control))
    {
        return Err(AppError::State("invalid worktree metadata".into()));
    }
    Ok(())
}

pub(crate) fn parse_worktrees_list(
    host_id: String,
    bytes: &[u8],
) -> Result<WorktreeInventory, AppError> {
    if bytes.is_empty() || bytes.len() > MAX_WORKTREES_LIST_BYTES {
        return Err(AppError::State("invalid worktree inventory size".into()));
    }
    let wire: WireWorktreeList = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid worktree inventory response".into()))?;
    if wire.roots.len() > MAX_WORKTREES_ROOTS || wire.repos.len() > MAX_WORKTREES_REPOS {
        return Err(AppError::State("worktree inventory exceeds limits".into()));
    }
    for root in &wire.roots {
        if !valid_abs_path(root) {
            return Err(AppError::State("invalid worktree root path".into()));
        }
    }
    for repo in &wire.repos {
        if !valid_abs_path(&repo.repo_root)
            || repo.repo_name.is_empty()
            || repo.repo_name.len() > 256
            || repo.repo_name.chars().any(char::is_control)
            || repo.worktrees.len() > MAX_WORKTREES_PER_REPO
        {
            return Err(AppError::State(
                "invalid worktree repository metadata".into(),
            ));
        }
        for worktree in &repo.worktrees {
            validate_worktree(worktree)?;
        }
    }
    Ok(WorktreeInventory {
        host_id,
        roots: wire.roots,
        repos: wire.repos,
    })
}

pub(crate) fn build_create_worktree_payload(
    request: &CreateWorktreeRequest,
) -> Result<Vec<u8>, AppError> {
    let repo_root = request.repo_root.trim();
    let branch = request.branch.trim();
    let base_ref = request
        .base_ref
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let path = request
        .path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if !valid_abs_path(repo_root)
        || !valid_git_ref(branch)
        || base_ref.is_some_and(|r| !valid_git_ref(r))
        || path.is_some_and(|p| !valid_abs_path(p))
    {
        return Err(AppError::State("invalid worktree create request".into()));
    }
    let mut body = serde_json::Map::new();
    body.insert(
        "repo_root".into(),
        serde_json::Value::String(repo_root.into()),
    );
    body.insert("branch".into(), serde_json::Value::String(branch.into()));
    if let Some(base_ref) = base_ref {
        body.insert(
            "base_ref".into(),
            serde_json::Value::String(base_ref.into()),
        );
    }
    if let Some(path) = path {
        body.insert("path".into(), serde_json::Value::String(path.into()));
    }
    body.insert(
        "create_branch".into(),
        serde_json::Value::Bool(request.create_branch),
    );
    let mut bytes = serde_json::to_vec(&serde_json::Value::Object(body))
        .map_err(|e| AppError::State(e.to_string()))?;
    bytes.push(b'\n');
    if bytes.len() > MAX_WORKTREES_REQUEST_BYTES {
        return Err(AppError::State("worktree create request too large".into()));
    }
    Ok(bytes)
}

pub(crate) fn parse_create_worktree_response(bytes: &[u8]) -> Result<Worktree, AppError> {
    if bytes.is_empty() || bytes.len() > MAX_WORKTREES_RESPONSE_BYTES {
        return Err(AppError::State(
            "invalid worktree create response size".into(),
        ));
    }
    let wire: WireCreateWorktreeResponse = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid worktree create response".into()))?;
    validate_worktree(&wire.worktree)?;
    Ok(wire.worktree)
}

pub(crate) fn build_remove_worktree_payload(path: &str, force: bool) -> Result<Vec<u8>, AppError> {
    let path = path.trim();
    if !valid_abs_path(path) {
        return Err(AppError::State("invalid worktree path".into()));
    }
    let mut bytes = serde_json::to_vec(&serde_json::json!({
        "path": path,
        "force": force,
    }))
    .map_err(|e| AppError::State(e.to_string()))?;
    bytes.push(b'\n');
    if bytes.len() > MAX_WORKTREES_REQUEST_BYTES {
        return Err(AppError::State("worktree remove request too large".into()));
    }
    Ok(bytes)
}

pub(crate) fn parse_remove_worktree_response(bytes: &[u8]) -> Result<String, AppError> {
    if bytes.is_empty() || bytes.len() > MAX_WORKTREES_RESPONSE_BYTES {
        return Err(AppError::State(
            "invalid worktree remove response size".into(),
        ));
    }
    let wire: WireRemoveWorktreeResponse = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid worktree remove response".into()))?;
    if !wire.removed || !valid_abs_path(&wire.path) {
        return Err(AppError::State(
            "host did not confirm worktree removal".into(),
        ));
    }
    Ok(wire.path)
}

fn remote_error_or(stderr: &[u8], fallback: &str) -> AppError {
    let text: String = String::from_utf8_lossy(stderr)
        .chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .collect();
    let trimmed = text.trim();
    if trimmed.is_empty() {
        AppError::State(fallback.into())
    } else {
        AppError::State(trimmed.chars().take(512).collect())
    }
}

impl AppCore {
    pub async fn list_worktrees(
        self: &Arc<Self>,
        host_id: String,
    ) -> Result<WorktreeInventory, AppError> {
        let core = self.clone();
        dispatch(async move {
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "worktree query belongs to another host".into(),
                ));
            }
            let output = tokio::time::timeout(
                Duration::from_secs(20),
                connection
                    .ssh
                    .exec("\"$HOME/.local/bin/kite-node\" worktrees list", &[]),
            )
            .await
            .map_err(|_| AppError::State("worktree list timed out".into()))??;
            if output.exit_status != Some(0) {
                return Err(remote_error_or(
                    &output.stderr,
                    "host worktree list unavailable; check matching host version",
                ));
            }
            parse_worktrees_list(host_id, &output.stdout)
        })
        .await
    }

    pub async fn create_worktree(
        self: &Arc<Self>,
        host_id: String,
        request: CreateWorktreeRequest,
    ) -> Result<Worktree, AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let payload = build_create_worktree_payload(&request)?;
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "worktree create belongs to another host".into(),
                ));
            }
            let output = tokio::time::timeout(
                Duration::from_secs(30),
                connection
                    .ssh
                    .exec("\"$HOME/.local/bin/kite-node\" worktrees create", &payload),
            )
            .await
            .map_err(|_| AppError::State("worktree create timed out".into()))??;
            if output.exit_status != Some(0) {
                return Err(remote_error_or(
                    &output.stderr,
                    "host worktree creation failed; check matching host version",
                ));
            }
            parse_create_worktree_response(&output.stdout)
        })
        .await
    }

    pub async fn remove_worktree(
        self: &Arc<Self>,
        host_id: String,
        path: String,
        force: bool,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _guard = core.operations.lock().await;
            let payload = build_remove_worktree_payload(&path, force)?;
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "worktree remove belongs to another host".into(),
                ));
            }
            let output = tokio::time::timeout(
                Duration::from_secs(30),
                connection
                    .ssh
                    .exec("\"$HOME/.local/bin/kite-node\" worktrees remove", &payload),
            )
            .await
            .map_err(|_| AppError::State("worktree remove timed out".into()))??;
            if output.exit_status != Some(0) {
                return Err(remote_error_or(
                    &output.stderr,
                    "host worktree removal failed; check matching host version",
                ));
            }
            parse_remove_worktree_response(&output.stdout)?;
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_worktree_inventory_and_rejects_invalid_paths() {
        let payload = serde_json::to_vec(&json!({
            "roots": ["/home/user/workspace"],
            "repos": [{
                "repo_root": "/home/user/workspace/Kite",
                "repo_name": "Kite",
                "worktrees": [
                    {
                        "path": "/home/user/workspace/Kite",
                        "branch": "main",
                        "head_sha": "e494561",
                        "linked": false,
                        "dirty": false,
                        "active_session_ids": [],
                        "write_locked_by": null
                    },
                    {
                        "path": "/home/user/workspace/Kite-feat",
                        "branch": "feat/control-room",
                        "head_sha": "1234abcd",
                        "linked": true,
                        "dirty": true,
                        "active_session_ids": ["sess-1"],
                        "write_locked_by": "sess-1"
                    }
                ]
            }]
        }))
        .unwrap();
        let inventory = parse_worktrees_list("host-1".into(), &payload).unwrap();
        assert_eq!(inventory.host_id, "host-1");
        assert_eq!(inventory.roots, vec!["/home/user/workspace"]);
        assert_eq!(inventory.repos.len(), 1);
        assert_eq!(inventory.repos[0].worktrees.len(), 2);
        assert!(inventory.repos[0].worktrees[1].linked);
        assert_eq!(
            inventory.repos[0].worktrees[1].write_locked_by.as_deref(),
            Some("sess-1")
        );

        let bad = serde_json::to_vec(&json!({
            "roots": ["relative/path"],
            "repos": []
        }))
        .unwrap();
        assert!(parse_worktrees_list("host-1".into(), &bad).is_err());
    }

    #[test]
    fn builds_and_validates_create_and_remove_worktree_payloads() {
        let create = build_create_worktree_payload(&CreateWorktreeRequest {
            repo_root: "/home/user/Kite".into(),
            branch: "feat/worktrees".into(),
            base_ref: Some("origin/main".into()),
            path: Some("/home/user/Kite-wt".into()),
            create_branch: true,
        })
        .unwrap();
        assert!(create.ends_with(b"\n"));
        let parsed: serde_json::Value = serde_json::from_slice(&create).unwrap();
        assert_eq!(parsed["repo_root"], "/home/user/Kite");
        assert_eq!(parsed["branch"], "feat/worktrees");
        assert_eq!(parsed["base_ref"], "origin/main");
        assert_eq!(parsed["path"], "/home/user/Kite-wt");
        assert_eq!(parsed["create_branch"], true);

        assert!(
            build_create_worktree_payload(&CreateWorktreeRequest {
                repo_root: "/home/user/../etc".into(),
                branch: "main".into(),
                base_ref: None,
                path: None,
                create_branch: false,
            })
            .is_err()
        );
        assert!(
            build_create_worktree_payload(&CreateWorktreeRequest {
                repo_root: "/home/user/Kite".into(),
                branch: "-evil".into(),
                base_ref: None,
                path: None,
                create_branch: true,
            })
            .is_err()
        );

        let remove = build_remove_worktree_payload("/home/user/Kite-wt", false).unwrap();
        assert!(remove.ends_with(b"\n"));
        let parsed: serde_json::Value = serde_json::from_slice(&remove).unwrap();
        assert_eq!(parsed["path"], "/home/user/Kite-wt");
        assert_eq!(parsed["force"], false);
        assert!(build_remove_worktree_payload("relative/wt", false).is_err());

        let created = parse_create_worktree_response(
            br#"{"worktree":{"path":"/home/user/Kite-wt","branch":"feat/worktrees","head_sha":"abc123","linked":true,"dirty":false,"active_session_ids":[],"write_locked_by":null}}"#,
        )
        .unwrap();
        assert_eq!(created.branch, "feat/worktrees");
        assert_eq!(
            parse_remove_worktree_response(br#"{"removed":true,"path":"/home/user/Kite-wt"}"#)
                .unwrap(),
            "/home/user/Kite-wt"
        );
        assert!(
            parse_remove_worktree_response(br#"{"removed":false,"path":"/home/user/Kite-wt"}"#)
                .is_err()
        );
    }

    #[test]
    fn sanitizes_git_workspace_fact_payloads() {
        let valid = sanitize_git_workspace(GitWorkspace {
            repo_name: "Kite".into(),
            repo_root: "/home/user/Kite".into(),
            branch: "main".into(),
            linked: false,
            write_locked: true,
        });
        assert!(valid.is_some());

        let invalid = sanitize_git_workspace(GitWorkspace {
            repo_name: "Kite".into(),
            repo_root: "not-abs".into(),
            branch: "main".into(),
            linked: false,
            write_locked: false,
        });
        assert!(invalid.is_none());
    }
}
