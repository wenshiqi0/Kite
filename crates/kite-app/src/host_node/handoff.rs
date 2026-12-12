//! Read-only bounded session handoff brief over the host backend (`kite-node session-handoff-brief`).
use super::*;

const MAX_HANDOFF_STDOUT: usize = 64 * 1024;
const MAX_HANDOFF_STDERR: usize = 4 * 1024;
const MAX_TERMINAL_PATH_BYTES: usize = 1024;
const HANDOFF_TIMEOUT: Duration = Duration::from_secs(15);

fn validate_session_id(raw: &str) -> Result<()> {
    if !(32..=64).contains(&raw.len())
        || !raw
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(Error::Protocol("invalid session ID"));
    }
    Ok(())
}

fn validate_terminal_path(raw: &str) -> Result<()> {
    if raw.is_empty()
        || raw.len() > MAX_TERMINAL_PATH_BYTES
        || raw.starts_with('-')
        || raw.chars().any(char::is_control)
    {
        return Err(Error::Protocol("invalid terminal path"));
    }
    Ok(())
}

fn validate_brief_params(params: &Value) -> Result<(String, Option<String>)> {
    let obj = params.as_object().ok_or(Error::Protocol(
        "session-handoff-brief params must be an object",
    ))?;
    for key in obj.keys() {
        if !matches!(key.as_str(), "session_id" | "terminal_path") {
            return Err(Error::Protocol("unknown session-handoff-brief option"));
        }
    }
    let session_id = obj
        .get("session_id")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("session-handoff-brief requires session_id"))?;
    validate_session_id(session_id)?;
    let terminal_path = match obj.get("terminal_path") {
        None | Some(Value::Null) => None,
        Some(Value::String(value)) => {
            validate_terminal_path(value)?;
            Some(value.clone())
        }
        Some(_) => return Err(Error::Protocol("invalid terminal path")),
    };
    Ok((session_id.to_owned(), terminal_path))
}

fn validate_brief_response(value: &Value, expected_session_id: &str) -> Result<()> {
    let obj = value
        .as_object()
        .ok_or(Error::Protocol("invalid session handoff brief response"))?;
    let returned_id = obj
        .get("session_id")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("handoff brief missing session_id"))?;
    if returned_id != expected_session_id {
        return Err(Error::Protocol("handoff brief session_id mismatch"));
    }
    if !obj.get("title").is_some_and(Value::is_string)
        || !obj.get("provider").is_some_and(Value::is_string)
        || !obj.get("recent_summary").is_some_and(Value::is_string)
        || !obj.get("suggested_prompt").is_some_and(Value::is_string)
        || !obj.get("captured_ms").is_some_and(|v| v.as_u64().is_some())
    {
        return Err(Error::Protocol("handoff brief missing required fields"));
    }
    Ok(())
}

pub(super) fn cli(args: &[String]) -> Result<NodeRequest> {
    let mut session_id: Option<String> = None;
    let mut terminal_path: Option<String> = None;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--session" => {
                if session_id.is_some() || index + 1 >= args.len() {
                    return Err(Error::Config(
                        "session-handoff-brief requires --session ID [--terminal-path PATH|none]",
                    ));
                }
                let value = &args[index + 1];
                validate_session_id(value)?;
                session_id = Some(value.clone());
                index += 2;
            }
            "--terminal-path" => {
                if terminal_path.is_some() || index + 1 >= args.len() {
                    return Err(Error::Config(
                        "session-handoff-brief requires --session ID [--terminal-path PATH|none]",
                    ));
                }
                let value = &args[index + 1];
                validate_terminal_path(value)?;
                terminal_path = Some(value.clone());
                index += 2;
            }
            _ => {
                return Err(Error::Config(
                    "session-handoff-brief requires --session ID [--terminal-path PATH|none]",
                ));
            }
        }
    }
    let session_id = session_id.ok_or(Error::Config(
        "session-handoff-brief requires --session ID [--terminal-path PATH|none]",
    ))?;
    let mut params = serde_json::Map::new();
    params.insert("session_id".into(), json!(session_id));
    if let Some(terminal_path) = terminal_path {
        params.insert("terminal_path".into(), json!(terminal_path));
    }
    Ok(NodeRequest {
        method: "session-handoff-brief".into(),
        args: vec![],
        params: Value::Object(params),
    })
}

pub(super) async fn brief(config: &Config, params: &Value) -> Result<Value> {
    let (session_id, requested_terminal_path) = validate_brief_params(params)?;
    let terminal_path_arg = match requested_terminal_path {
        Some(value) => {
            if !is_allowed_terminal_path(config, &value) {
                return Err(Error::Protocol("unconfigured terminal binary"));
            }
            value
        }
        None => effective_terminal_path(config),
    };

    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("session-handoff-brief")
        .arg("--session")
        .arg(&session_id)
        .arg("--terminal-path")
        .arg(&terminal_path_arg)
        .envs(&config.environment)
        .env("KITE_HOST_BACKEND_PATH", &config.backend)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    tokio::time::timeout(HANDOFF_TIMEOUT, async {
        let mut child = command.spawn()?;
        let stdout_pipe = child
            .stdout
            .take()
            .ok_or(Error::Protocol("missing handoff stdout"))?;
        let stderr_pipe = child
            .stderr
            .take()
            .ok_or(Error::Protocol("missing handoff stderr"))?;

        let read_stdout = async {
            let mut buf = Vec::new();
            stdout_pipe
                .take((MAX_HANDOFF_STDOUT + 1) as u64)
                .read_to_end(&mut buf)
                .await?;
            Ok::<Vec<u8>, std::io::Error>(buf)
        };
        let read_stderr = async {
            let mut buf = Vec::new();
            stderr_pipe
                .take(MAX_HANDOFF_STDERR as u64)
                .read_to_end(&mut buf)
                .await?;
            Ok::<Vec<u8>, std::io::Error>(buf)
        };
        let (stdout, stderr) = tokio::try_join!(read_stdout, read_stderr)?;
        if stdout.len() > MAX_HANDOFF_STDOUT {
            let _ = child.kill().await;
            return Err(Error::Protocol(
                "session handoff brief exceeds 64 KiB limit",
            ));
        }
        let status = child.wait().await?;
        if !status.success() {
            let detail = String::from_utf8_lossy(&stderr).trim().to_string();
            let message = if detail.is_empty() {
                format!("handoff backend exited {:?}", status.code())
            } else {
                detail
            };
            return Err(Error::Remote(message));
        }
        let value: Value = serde_json::from_slice(&stdout)?;
        validate_brief_response(&value, &session_id)?;
        Ok(value)
    })
    .await
    .map_err(|_| Error::Protocol("session handoff brief timed out"))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_validates_session_id_and_optional_terminal_path() {
        let sid = "a".repeat(32);
        let req = cli(&["--session".into(), sid.clone()]).unwrap();
        assert_eq!(req.method, "session-handoff-brief");
        assert_eq!(req.params["session_id"], sid);
        assert!(req.params.get("terminal_path").is_none());

        let with_terminal_path = cli(&[
            "--session".into(),
            sid.clone(),
            "--terminal-path".into(),
            "none".into(),
        ])
        .unwrap();
        assert_eq!(with_terminal_path.params["terminal_path"], "none");

        assert!(cli(&[]).is_err());
        assert!(cli(&["--session".into(), "too-short".into()]).is_err());
        assert!(cli(&["--session".into(), "A".repeat(32)]).is_err());
        assert!(cli(&["--session".into(), sid.clone(), "--extra".into()]).is_err());
        assert!(
            cli(&[
                "--session".into(),
                sid,
                "--terminal-path".into(),
                "--injected".into()
            ])
            .is_err()
        );
    }

    #[tokio::test]
    async fn brief_round_trips_over_node_socket_and_enforces_64k_cap_and_herdr_whitelist() {
        let root = tempfile::tempdir().unwrap();
        let cfg = super::super::tests::config(root.path());
        let socket_path = cfg.socket.clone();
        let backend_path = cfg.backend.clone();
        let sid = "b".repeat(32);

        let task = tokio::spawn(serve(cfg));
        for _ in 0..100 {
            if socket_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }

        // Write the fixture Python adapter after serve() binds the socket (serve() syncs embedded backend on startup).
        fs::write(
            &backend_path,
            r#"import json, sys
args = sys.argv[1:]
sid = args[args.index("--session") + 1]
terminal_path = args[args.index("--terminal-path") + 1]
if sid.startswith("f"):
    sys.stdout.write("x" * (65 * 1024))
else:
    print(json.dumps({
        "session_id": sid,
        "title": "Wave 3 Task",
        "provider": "codex",
        "cwd": "/tmp/demo",
        "recent_summary": f"User: finish handoff ({terminal_path})",
        "suggested_prompt": "Continue Wave 3 Task",
        "captured_ms": 1733900000000
    }))
"#,
        )
        .unwrap();

        let status = rpc(&socket_path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(status["handoffApi"], 1);

        let result = rpc(
            &socket_path,
            cli(&[
                "--session".into(),
                sid.clone(),
                "--terminal-path".into(),
                "none".into(),
            ])
            .unwrap(),
        )
        .await
        .unwrap();
        assert_eq!(result["session_id"], sid);
        assert_eq!(result["provider"], "codex");
        assert_eq!(result["recent_summary"], "User: finish handoff (none)");

        let unconfigured = rpc(
            &socket_path,
            cli(&[
                "--session".into(),
                sid.clone(),
                "--terminal-path".into(),
                "/bin/ls".into(),
            ])
            .unwrap(),
        )
        .await;
        assert!(unconfigured.is_err());

        let oversized = rpc(
            &socket_path,
            cli(&["--session".into(), "f".repeat(32)]).unwrap(),
        )
        .await;
        assert!(oversized.is_err());

        task.abort();
    }

    #[tokio::test]
    async fn host_node_handoff_brief_parses_cleanly_through_core_parser() {
        let root = tempfile::tempdir().unwrap();
        let cfg = super::super::tests::config(root.path());
        let socket_path = cfg.socket.clone();
        let backend_path = cfg.backend.clone();
        let sid = "c".repeat(32);

        let task = tokio::spawn(serve(cfg));
        for _ in 0..100 {
            if socket_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }

        // Emit the exact wire schema produced by `packages/providers/src/handoff.ts`.
        fs::write(
            &backend_path,
            r#"import json, sys
args = sys.argv[1:]
sid = args[args.index("--session") + 1]
print(json.dumps({
    "session_id": sid,
    "title": "Wave 3 Integration",
    "provider": "codex",
    "cwd": "/home/user/Kite",
    "git_workspace": {
        "repo_name": "Kite",
        "repo_root": "/home/user/Kite",
        "branch": "feat/wave3-p2-workflow",
        "linked": True,
        "write_locked": False
    },
    "git_status_summary": "M crates/kite-app/src/core.rs",
    "git_diff_stat": "1 file changed, 12 insertions(+)",
    "recent_summary": "User: ship wave 3\nAssistant: contract locked",
    "suggested_prompt": "Continue Wave 3 integration from feat/wave3-p2-workflow.",
    "captured_ms": 1733900000123
}))
"#,
        )
        .unwrap();

        let wire_value = rpc(
            &socket_path,
            cli(&[
                "--session".into(),
                sid.clone(),
                "--terminal-path".into(),
                "none".into(),
            ])
            .unwrap(),
        )
        .await
        .unwrap();
        let wire_bytes = serde_json::to_vec(&wire_value).unwrap();
        let parsed = crate::core::parse_session_handoff_brief(
            "host-1".into(),
            "wen-h255".into(),
            &sid,
            &wire_bytes,
        )
        .unwrap();
        assert_eq!(parsed.source_host_id, "host-1");
        assert_eq!(parsed.source_host_label, "wen-h255");
        assert_eq!(parsed.source_session_id, sid);
        assert_eq!(parsed.source_provider, "codex");
        assert_eq!(parsed.title, "Wave 3 Integration");
        assert_eq!(parsed.cwd.as_deref(), Some("/home/user/Kite"));
        assert_eq!(
            parsed.git_workspace.as_ref().map(|w| (
                w.repo_name.as_str(),
                w.branch.as_str(),
                w.linked,
                w.write_locked
            )),
            Some(("Kite", "feat/wave3-p2-workflow", true, false))
        );
        assert_eq!(
            parsed.git_status_summary.as_deref(),
            Some("M crates/kite-app/src/core.rs")
        );
        assert_eq!(
            parsed.git_diff_stat.as_deref(),
            Some("1 file changed, 12 insertions(+)")
        );
        assert_eq!(
            parsed.recent_summary,
            "User: ship wave 3\nAssistant: contract locked"
        );
        assert!(parsed.suggested_prompt.contains("feat/wave3-p2-workflow"));
        assert_eq!(parsed.captured_ms, 1733900000123);

        task.abort();
    }

    #[tokio::test]
    async fn host_catalog_auto_delegation_and_handoff_provenance_round_trip_into_core_snapshot() {
        use kite_agent::sessions::{Catalog, DelegationPolicy};
        use std::collections::BTreeMap;
        use std::sync::{Arc, Mutex};

        struct MemSecrets(Mutex<BTreeMap<String, Vec<u8>>>);
        impl crate::SecretStorage for MemSecrets {
            fn read(&self, name: &str) -> std::result::Result<Option<Vec<u8>>, String> {
                Ok(self.0.lock().unwrap().get(name).cloned())
            }
            fn write(&self, name: &str, value: &[u8]) -> std::result::Result<(), String> {
                self.0.lock().unwrap().insert(name.into(), value.to_vec());
                Ok(())
            }
        }
        struct Silent;
        impl crate::Observer for Silent {
            fn changed(&self, _: crate::Snapshot) {}
        }

        let parent_id = "1".repeat(32);
        let child_id = "2".repeat(32);
        let handoff_id = "3".repeat(32);

        // Exact host wire JSON emitted by `packages/protocol` / `packages/providers/src/catalog.ts`.
        let parent_catalog_wire = json!({
            "revision": 4,
            "now_ms": 1733900000200i64,
            "sessions": [
                {
                    "id": parent_id,
                    "provider": "codex",
                    "reference": {
                        "source": "kite:codex",
                        "agent": "codex",
                        "kind": "id",
                        "value": "thr-parent"
                    },
                    "title": "Coordinator Task",
                    "automatic_title": false,
                    "preview": "Running subtasks",
                    "cwd": "/home/user/Kite",
                    "archived": false,
                    "created_ms": 100,
                    "updated_ms": 200,
                    "terminal_id": "hc:t1",
                    "pane_id": "hc:t1",
                    "workspace_id": "default",
                    "agent_name": "Codex",
                    "subagents": [
                        {
                            "id": "sub-1",
                            "parent_id": "thr-parent",
                            "name": "Local worker",
                            "task": "audit",
                            "status": "done",
                            "updated_ms": 180
                        }
                    ]
                },
                {
                    "id": handoff_id,
                    "provider": "claude",
                    "reference": null,
                    "title": "Handed-off Task",
                    "automatic_title": false,
                    "preview": "",
                    "cwd": "/home/user/Kite",
                    "archived": false,
                    "created_ms": 150,
                    "updated_ms": 150,
                    "terminal_id": "",
                    "pane_id": "",
                    "workspace_id": "",
                    "agent_name": "",
                    "subagents": [],
                    "handoff": {
                        "from_host_id": "host-b",
                        "from_machine": "wen-mini",
                        "from_session_id": child_id,
                        "from_provider": "antigravity",
                        "from_title": "Original Subtask",
                        "handed_off_at_ms": 1733900000150i64
                    }
                }
            ]
        });
        let child_catalog_wire = json!({
            "revision": 2,
            "now_ms": 1733900000210i64,
            "sessions": [
                {
                    "id": child_id,
                    "provider": "antigravity",
                    "reference": {
                        "source": "kite:harness",
                        "agent": "antigravity",
                        "kind": "id",
                        "value": "00000000-0000-0000-0000-0000000000aa"
                    },
                    "title": "Build Core",
                    "automatic_title": false,
                    "preview": "",
                    "cwd": "/home/user/Kite",
                    "archived": false,
                    "created_ms": 120,
                    "updated_ms": 210,
                    "terminal_id": "kite-harness-1",
                    "pane_id": "kite-harness-1",
                    "workspace_id": "kite-harness",
                    "agent_name": "Antigravity",
                    "subagents": [],
                    "delegation": {
                        "parent": {
                            "machine": "wen-h255",
                            "sessionId": parent_id,
                            "provider": "codex"
                        },
                        "label": "Build Wave 3",
                        "role": "builder",
                        "policy": "auto",
                        "worktreeIsolated": false,
                        "writeLock": true,
                        "inheritedFromParent": true
                    }
                }
            ]
        });

        let parent_catalog: Catalog = serde_json::from_value(parent_catalog_wire).unwrap();
        let child_catalog: Catalog = serde_json::from_value(child_catalog_wire).unwrap();
        assert_eq!(
            child_catalog.sessions[0]
                .delegation
                .as_ref()
                .map(|d| (d.policy, d.inherited_from_parent)),
            Some((DelegationPolicy::Auto, Some(true)))
        );
        assert_eq!(
            parent_catalog.sessions[1]
                .handoff
                .as_ref()
                .map(|h| (h.from_session_id.as_str(), h.from_provider.as_str())),
            Some((child_id.as_str(), "antigravity"))
        );

        let dir = tempfile::tempdir().unwrap();
        let store = kite_store::Store::open(dir.path()).unwrap();
        store
            .write_document(
                "sessions",
                &json!({
                    "catalogs": {
                        "host-a": parent_catalog.sessions,
                        "host-b": child_catalog.sessions
                    },
                    "selected": {},
                    "revisions": {
                        "host-a": parent_catalog.revision,
                        "host-b": child_catalog.revision
                    },
                    "machines": {
                        "host-a": "wen-h255",
                        "host-b": "wen-mini"
                    }
                }),
            )
            .unwrap();
        drop(store);

        let secrets = Arc::new(MemSecrets(Mutex::new(BTreeMap::new())));
        let client = crate::ClientCore::new(secrets, Arc::new(Silent));
        client
            .initialize(
                dir.path().to_path_buf(),
                "integration-test".into(),
                crate::LegacyImport {
                    source: "test".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
        client
            .save_host(crate::SavedHost {
                id: "host-a".into(),
                host: "wen-h255.ts.net".into(),
                port: 22,
                username: "user".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            })
            .await
            .unwrap();
        client
            .save_host(crate::SavedHost {
                id: "host-b".into(),
                host: "wen-mini.ts.net".into(),
                port: 22,
                username: "user".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            })
            .await
            .unwrap();

        let snapshot = client.snapshot();
        let ws_a = snapshot
            .host_connections
            .iter()
            .find(|ws| ws.host_id == "host-a")
            .unwrap();
        let parent_view = ws_a.sessions.iter().find(|s| s.id == parent_id).unwrap();
        assert_eq!(parent_view.associated_tasks.len(), 2);
        let delegated = parent_view
            .associated_tasks
            .iter()
            .find(|task| {
                task.session
                    .as_ref()
                    .is_some_and(|s| s.session_id == child_id)
            })
            .expect("cross-host delegated task associated onto parent");
        assert_eq!(delegated.delegation_policy.as_deref(), Some("auto"));
        assert!(delegated.inherited_from_parent);
        assert_eq!(delegated.role.as_deref(), Some("builder"));
        assert_eq!(delegated.label.as_deref(), Some("Build Wave 3"));
        assert_eq!(
            delegated.session.as_ref().map(|s| s.host_id.as_str()),
            Some("host-b")
        );
        assert_eq!(
            parent_view.workflow_summary,
            Some(crate::WorkflowStageSummary {
                total: 2,
                running: 0,
                waiting_approval: 0,
                waiting_question: 0,
                completed: 1,
                failed: 0,
            })
        );

        let handed_off_view = ws_a.sessions.iter().find(|s| s.id == handoff_id).unwrap();
        let origin = handed_off_view
            .handoff
            .as_ref()
            .expect("handoff provenance projected onto ConversationSession");
        assert_eq!(origin.from_host_id.as_deref(), Some("host-b"));
        assert_eq!(origin.from_machine.as_deref(), Some("wen-mini"));
        assert_eq!(origin.from_session_id, child_id);
        assert_eq!(origin.from_provider, "antigravity");
        assert_eq!(origin.from_title.as_deref(), Some("Original Subtask"));
        assert_eq!(origin.handed_off_at_ms, 1733900000150);
    }
}
