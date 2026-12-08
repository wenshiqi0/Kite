//! Validated Git worktree management over the host backend (`kite-node worktrees`).
use super::*;
use std::path::Component;

const MAX_WORKTREE_STDOUT: usize = 1024 * 1024;
const MAX_WORKTREE_STDERR: usize = 4 * 1024;
const MAX_PATH_BYTES: usize = 1024;
const MAX_REF_BYTES: usize = 128;
const WORKTREE_TIMEOUT: Duration = Duration::from_secs(20);

fn validate_abs_path(raw: &str, message: &'static str) -> Result<()> {
    if raw.is_empty()
        || raw.len() > MAX_PATH_BYTES
        || raw.starts_with('-')
        || raw.chars().any(char::is_control)
    {
        return Err(Error::Protocol(message));
    }
    let path = Path::new(raw);
    if !path.is_absolute()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(Error::Protocol(message));
    }
    Ok(())
}

fn validate_git_ref(raw: &str, message: &'static str) -> Result<()> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_REF_BYTES
        || trimmed.starts_with('-')
        || trimmed
            .chars()
            .any(|ch| ch.is_control() || ch.is_whitespace())
    {
        return Err(Error::Protocol(message));
    }
    Ok(())
}

fn validate_list_params(params: &Value) -> Result<Option<String>> {
    if params.is_null() {
        return Ok(None);
    }
    let obj = params
        .as_object()
        .ok_or(Error::Protocol("worktrees list params must be an object"))?;
    for key in obj.keys() {
        if key != "repo" {
            return Err(Error::Protocol("unknown worktrees list option"));
        }
    }
    match obj.get("repo") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(repo)) => {
            validate_abs_path(repo, "invalid worktree repo path")?;
            Ok(Some(repo.clone()))
        }
        Some(_) => Err(Error::Protocol("invalid worktree repo path")),
    }
}

fn validate_create_params(params: &Value) -> Result<Value> {
    let obj = params
        .as_object()
        .ok_or(Error::Protocol("worktrees create params must be an object"))?;
    for key in obj.keys() {
        if !matches!(
            key.as_str(),
            "repo_root" | "branch" | "base_ref" | "path" | "create_branch"
        ) {
            return Err(Error::Protocol("unknown worktrees create field"));
        }
    }
    let repo_root = obj
        .get("repo_root")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("worktrees create requires repo_root"))?;
    validate_abs_path(repo_root, "invalid worktree repo_root")?;

    let branch = obj
        .get("branch")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("worktrees create requires branch"))?;
    validate_git_ref(branch, "invalid worktree branch name")?;

    let mut clean = serde_json::Map::new();
    clean.insert("repo_root".into(), json!(repo_root));
    clean.insert("branch".into(), json!(branch.trim()));

    if let Some(value) = obj.get("base_ref")
        && !value.is_null()
    {
        let base_ref = value
            .as_str()
            .ok_or(Error::Protocol("invalid worktree base_ref"))?;
        if !base_ref.trim().is_empty() {
            validate_git_ref(base_ref, "invalid worktree base_ref")?;
            clean.insert("base_ref".into(), json!(base_ref.trim()));
        }
    }
    if let Some(value) = obj.get("path")
        && !value.is_null()
    {
        let target = value
            .as_str()
            .ok_or(Error::Protocol("invalid worktree path"))?;
        if !target.is_empty() {
            validate_abs_path(target, "invalid worktree path")?;
            clean.insert("path".into(), json!(target));
        }
    }
    if let Some(value) = obj.get("create_branch")
        && !value.is_null()
    {
        let create_branch = value
            .as_bool()
            .ok_or(Error::Protocol("invalid create_branch flag"))?;
        clean.insert("create_branch".into(), json!(create_branch));
    }

    Ok(Value::Object(clean))
}

fn validate_remove_params(params: &Value) -> Result<Value> {
    let obj = params
        .as_object()
        .ok_or(Error::Protocol("worktrees remove params must be an object"))?;
    for key in obj.keys() {
        if !matches!(key.as_str(), "path" | "force") {
            return Err(Error::Protocol("unknown worktrees remove field"));
        }
    }
    let path = obj
        .get("path")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("worktrees remove requires path"))?;
    validate_abs_path(path, "invalid worktree path")?;

    let mut clean = serde_json::Map::new();
    clean.insert("path".into(), json!(path));
    if let Some(value) = obj.get("force")
        && !value.is_null()
    {
        let force = value
            .as_bool()
            .ok_or(Error::Protocol("invalid force flag"))?;
        clean.insert("force".into(), json!(force));
    }
    Ok(Value::Object(clean))
}

pub(super) async fn cli(args: &[String]) -> Result<NodeRequest> {
    match args.first().map(String::as_str) {
        Some("list") => match args {
            [_] => Ok(NodeRequest::new("worktrees-list")),
            [_, flag, repo] if flag == "--repo" => {
                validate_abs_path(repo, "invalid worktree repo path")?;
                let mut req = NodeRequest::new("worktrees-list");
                req.params = json!({ "repo": repo });
                Ok(req)
            }
            _ => Err(Error::Config(
                "worktrees list accepts only optional --repo PATH",
            )),
        },
        Some("create") => {
            if args.len() != 1 {
                return Err(Error::Config("worktrees create uses stdin JSON only"));
            }
            let params = tokio::time::timeout(
                Duration::from_secs(10),
                read_json(&mut BufReader::new(tokio::io::stdin())),
            )
            .await
            .map_err(|_| Error::Protocol("worktrees create input timed out"))??;
            let validated = validate_create_params(&params)?;
            let mut req = NodeRequest::new("worktrees-create");
            req.params = validated;
            Ok(req)
        }
        Some("remove") => {
            if args.len() != 1 {
                return Err(Error::Config("worktrees remove uses stdin JSON only"));
            }
            let params = tokio::time::timeout(
                Duration::from_secs(10),
                read_json(&mut BufReader::new(tokio::io::stdin())),
            )
            .await
            .map_err(|_| Error::Protocol("worktrees remove input timed out"))??;
            let validated = validate_remove_params(&params)?;
            let mut req = NodeRequest::new("worktrees-remove");
            req.params = validated;
            Ok(req)
        }
        _ => Err(Error::Config(
            "worktrees requires list [--repo PATH] | create | remove",
        )),
    }
}

async fn run_worktrees_backend(
    config: &Config,
    args: &[&str],
    stdin_payload: Option<&Value>,
) -> Result<Value> {
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("worktrees")
        .args(args)
        .envs(&config.environment)
        .env("KITE_HOST_BACKEND_PATH", &config.backend)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let stdin_bytes = match stdin_payload {
        Some(payload) => {
            command.stdin(Stdio::piped());
            let mut bytes = serde_json::to_vec(payload)?;
            bytes.push(b'\n');
            if bytes.len() > LIMIT {
                return Err(Error::Protocol("worktree request exceeds input limit"));
            }
            Some(bytes)
        }
        None => {
            command.stdin(Stdio::null());
            None
        }
    };

    tokio::time::timeout(WORKTREE_TIMEOUT, async {
        let mut child = command.spawn()?;
        if let Some(bytes) = stdin_bytes
            && let Some(mut stdin) = child.stdin.take()
        {
            stdin.write_all(&bytes).await?;
            stdin.shutdown().await?;
        }
        let stdout_pipe = child
            .stdout
            .take()
            .ok_or(Error::Protocol("missing worktree stdout"))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or(Error::Protocol("missing worktree stderr"))?;

        let read_stdout = async {
            let mut buf = Vec::new();
            stdout_pipe
                .take((MAX_WORKTREE_STDOUT + 1) as u64)
                .read_to_end(&mut buf)
                .await?;
            Ok::<Vec<u8>, std::io::Error>(buf)
        };
        let read_stderr = async {
            let mut buf = Vec::new();
            stderr_pipe
                .take(MAX_WORKTREE_STDERR as u64)
                .read_to_end(&mut buf)
                .await?;
            Ok::<Vec<u8>, std::io::Error>(buf)
        };
        let (stdout, stderr) = tokio::try_join!(read_stdout, read_stderr)?;
        let status = child.wait().await?;
        if stdout.len() > MAX_WORKTREE_STDOUT {
            return Err(Error::Protocol("worktree response exceeds 1 MiB limit"));
        }
        if !status.success() {
            let detail = String::from_utf8_lossy(&stderr).trim().to_string();
            let message = if detail.is_empty() {
                format!("worktree backend exited {:?}", status.code())
            } else {
                detail
            };
            return Err(Error::Remote(message));
        }
        Ok(serde_json::from_slice(&stdout)?)
    })
    .await
    .map_err(|_| Error::Protocol("worktree request timed out"))?
}

pub(super) async fn list(config: &Config, params: &Value) -> Result<Value> {
    let repo = validate_list_params(params)?;
    match repo.as_deref() {
        Some(path) => run_worktrees_backend(config, &["list", "--repo", path], None).await,
        None => run_worktrees_backend(config, &["list"], None).await,
    }
}

pub(super) async fn create(config: &Config, params: &Value) -> Result<Value> {
    let clean = validate_create_params(params)?;
    run_worktrees_backend(config, &["create"], Some(&clean)).await
}

pub(super) async fn remove(config: &Config, params: &Value) -> Result<Value> {
    let clean = validate_remove_params(params)?;
    run_worktrees_backend(config, &["remove"], Some(&clean)).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_paths_branches_and_rejects_injection() {
        assert_eq!(validate_list_params(&json!({})).unwrap(), None);
        assert_eq!(
            validate_list_params(&json!({"repo": "/workspace/demo"})).unwrap(),
            Some("/workspace/demo".into())
        );
        assert!(validate_list_params(&json!({"repo": "relative/path"})).is_err());
        assert!(validate_list_params(&json!({"repo": "/workspace/../etc"})).is_err());
        assert!(validate_list_params(&json!({"repo": "--exec"})).is_err());
        assert!(validate_list_params(&json!({"extra": true})).is_err());

        let create = validate_create_params(&json!({
            "repo_root": "/workspace/demo",
            "branch": "feat/wave2",
            "base_ref": "main",
            "path": "/workspace/demo-wt-wave2",
            "create_branch": true
        }))
        .unwrap();
        assert_eq!(create["branch"], "feat/wave2");

        assert!(
            validate_create_params(&json!({
                "repo_root": "/workspace/demo",
                "branch": "--upload-pack=bad"
            }))
            .is_err()
        );
        assert!(
            validate_create_params(&json!({
                "repo_root": "/workspace/demo",
                "branch": "feat/ok",
                "base_ref": "--bad"
            }))
            .is_err()
        );
        assert!(
            validate_create_params(&json!({
                "repo_root": "/workspace/demo",
                "branch": "feat/ok",
                "path": "/workspace/../escape"
            }))
            .is_err()
        );

        assert!(
            validate_remove_params(&json!({
                "path": "/workspace/demo-wt-1",
                "force": false
            }))
            .is_ok()
        );
        assert!(
            validate_remove_params(&json!({
                "path": "/workspace/demo-wt-1",
                "unknown": 1
            }))
            .is_err()
        );
    }

    #[tokio::test]
    async fn worktrees_backend_round_trip_preserves_stdout_json_and_stderr_errors() {
        let root = tempfile::tempdir().unwrap();
        let mut c = super::super::tests::config(root.path());
        c.backend = root.path().join("worktree-fixture.py");
        fs::write(
            &c.backend,
            r#"import json, sys
action = sys.argv[1]
sub = sys.argv[2]
assert action == "worktrees"
if sub == "list":
    repo = sys.argv[4] if len(sys.argv) == 5 and sys.argv[3] == "--repo" else None
    print(json.dumps({"roots": ["/ws"], "repos": [{"repo_root": repo or "/ws/demo", "repo_name": "demo", "worktrees": []}]}))
elif sub == "create":
    req = json.loads(sys.stdin.read())
    print(json.dumps({"worktree": {"path": "/ws/demo-wt", "branch": req["branch"], "head_sha": "abc", "linked": True, "dirty": False, "active_session_ids": [], "write_locked_by": None}}))
elif sub == "remove":
    req = json.loads(sys.stdin.read())
    if not req.get("force"):
        sys.stderr.write("worktree has uncommitted changes; pass force to remove\n")
        sys.exit(1)
    print(json.dumps({"removed": True, "path": req["path"]}))
"#,
        )
        .unwrap();

        let listed = list(&c, &json!({"repo": "/ws/demo"})).await.unwrap();
        assert_eq!(listed["repos"][0]["repo_root"], "/ws/demo");

        let created = create(&c, &json!({"repo_root": "/ws/demo", "branch": "feat/test"}))
            .await
            .unwrap();
        assert_eq!(created["worktree"]["branch"], "feat/test");

        let err = remove(&c, &json!({"path": "/ws/demo-wt", "force": false}))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("uncommitted changes"));

        let removed = remove(&c, &json!({"path": "/ws/demo-wt", "force": true}))
            .await
            .unwrap();
        assert_eq!(removed["removed"], true);

        // Cross-boundary wire round-trip: core builders -> host_node validators/exec -> core parsers
        let listed_bytes = serde_json::to_vec(&listed).unwrap();
        let inventory = crate::core::parse_worktrees_list("host-1".into(), &listed_bytes).unwrap();
        assert_eq!(inventory.host_id, "host-1");
        assert_eq!(inventory.roots, vec!["/ws"]);
        assert_eq!(inventory.repos[0].repo_root, "/ws/demo");

        let create_payload =
            crate::core::build_create_worktree_payload(&crate::core::CreateWorktreeRequest {
                repo_root: "/ws/demo".into(),
                branch: "feat/cross-boundary".into(),
                base_ref: Some("origin/main".into()),
                path: Some("/ws/demo-wt".into()),
                create_branch: true,
            })
            .unwrap();
        let create_json: Value = serde_json::from_slice(&create_payload).unwrap();
        let created_wire = create(&c, &create_json).await.unwrap();
        let created_core = crate::core::parse_create_worktree_response(
            &serde_json::to_vec(&created_wire).unwrap(),
        )
        .unwrap();
        assert_eq!(created_core.path, "/ws/demo-wt");
        assert_eq!(created_core.branch, "feat/cross-boundary");
        assert!(created_core.linked);

        let remove_payload =
            crate::core::build_remove_worktree_payload("/ws/demo-wt", true).unwrap();
        let remove_json: Value = serde_json::from_slice(&remove_payload).unwrap();
        let removed_wire = remove(&c, &remove_json).await.unwrap();
        let removed_path = crate::core::parse_remove_worktree_response(
            &serde_json::to_vec(&removed_wire).unwrap(),
        )
        .unwrap();
        assert_eq!(removed_path, "/ws/demo-wt");
    }
}
