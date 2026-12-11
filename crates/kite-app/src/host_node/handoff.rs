//! Read-only bounded session handoff brief over the host backend (`kite-node session-handoff-brief`).
use super::*;

const MAX_HANDOFF_STDOUT: usize = 64 * 1024;
const MAX_HANDOFF_STDERR: usize = 4 * 1024;
const MAX_HERDR_ARG_BYTES: usize = 1024;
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

fn validate_herdr_value(raw: &str) -> Result<()> {
    if raw.is_empty()
        || raw.len() > MAX_HERDR_ARG_BYTES
        || raw.starts_with('-')
        || raw.chars().any(char::is_control)
    {
        return Err(Error::Protocol("invalid herdr argument"));
    }
    Ok(())
}

fn validate_brief_params(params: &Value) -> Result<(String, Option<String>)> {
    let obj = params.as_object().ok_or(Error::Protocol(
        "session-handoff-brief params must be an object",
    ))?;
    for key in obj.keys() {
        if !matches!(key.as_str(), "session_id" | "herdr") {
            return Err(Error::Protocol("unknown session-handoff-brief option"));
        }
    }
    let session_id = obj
        .get("session_id")
        .and_then(Value::as_str)
        .ok_or(Error::Protocol("session-handoff-brief requires session_id"))?;
    validate_session_id(session_id)?;
    let herdr = match obj.get("herdr") {
        None | Some(Value::Null) => None,
        Some(Value::String(value)) => {
            validate_herdr_value(value)?;
            Some(value.clone())
        }
        Some(_) => return Err(Error::Protocol("invalid herdr argument")),
    };
    Ok((session_id.to_owned(), herdr))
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
    let mut herdr: Option<String> = None;
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--session" => {
                if session_id.is_some() || index + 1 >= args.len() {
                    return Err(Error::Config(
                        "session-handoff-brief requires --session ID [--herdr PATH|none]",
                    ));
                }
                let value = &args[index + 1];
                validate_session_id(value)?;
                session_id = Some(value.clone());
                index += 2;
            }
            "--herdr" => {
                if herdr.is_some() || index + 1 >= args.len() {
                    return Err(Error::Config(
                        "session-handoff-brief requires --session ID [--herdr PATH|none]",
                    ));
                }
                let value = &args[index + 1];
                validate_herdr_value(value)?;
                herdr = Some(value.clone());
                index += 2;
            }
            _ => {
                return Err(Error::Config(
                    "session-handoff-brief requires --session ID [--herdr PATH|none]",
                ));
            }
        }
    }
    let session_id = session_id.ok_or(Error::Config(
        "session-handoff-brief requires --session ID [--herdr PATH|none]",
    ))?;
    let mut params = serde_json::Map::new();
    params.insert("session_id".into(), json!(session_id));
    if let Some(herdr) = herdr {
        params.insert("herdr".into(), json!(herdr));
    }
    Ok(NodeRequest {
        method: "session-handoff-brief".into(),
        args: vec![],
        params: Value::Object(params),
    })
}

pub(super) async fn brief(config: &Config, params: &Value) -> Result<Value> {
    let (session_id, requested_herdr) = validate_brief_params(params)?;
    let herdr_arg = match requested_herdr {
        Some(value) => {
            if !is_allowed_herdr_arg(config, &value) {
                return Err(Error::Protocol("unconfigured herdr binary"));
            }
            value
        }
        None => effective_herdr_arg(config),
    };

    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("session-handoff-brief")
        .arg("--session")
        .arg(&session_id)
        .arg("--herdr")
        .arg(&herdr_arg)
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
    fn cli_validates_session_id_and_optional_herdr() {
        let sid = "a".repeat(32);
        let req = cli(&["--session".into(), sid.clone()]).unwrap();
        assert_eq!(req.method, "session-handoff-brief");
        assert_eq!(req.params["session_id"], sid);
        assert!(req.params.get("herdr").is_none());

        let with_herdr = cli(&[
            "--session".into(),
            sid.clone(),
            "--herdr".into(),
            "none".into(),
        ])
        .unwrap();
        assert_eq!(with_herdr.params["herdr"], "none");

        assert!(cli(&[]).is_err());
        assert!(cli(&["--session".into(), "too-short".into()]).is_err());
        assert!(cli(&["--session".into(), "A".repeat(32)]).is_err());
        assert!(cli(&["--session".into(), sid.clone(), "--extra".into()]).is_err());
        assert!(
            cli(&[
                "--session".into(),
                sid,
                "--herdr".into(),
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
herdr = args[args.index("--herdr") + 1]
if sid.startswith("f"):
    sys.stdout.write("x" * (65 * 1024))
else:
    print(json.dumps({
        "session_id": sid,
        "title": "Wave 3 Task",
        "provider": "codex",
        "cwd": "/tmp/demo",
        "recent_summary": f"User: finish handoff ({herdr})",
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
                "--herdr".into(),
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
                "--herdr".into(),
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
}
