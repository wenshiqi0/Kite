use super::{Error, NodeRequest, Result, wire};
use std::{process::Stdio, sync::Arc};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::UnixStream,
    process::Command,
    sync::Mutex,
};

pub async fn server<R, W>(
    mut input: R,
    output: W,
    mut command: Command,
    context: Option<Arc<super::turn_params::Proxy>>,
) -> Result<()>
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or(Error::Protocol("missing stdin"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or(Error::Protocol("missing stdout"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or(Error::Protocol("missing stderr"))?;
    let writer = Arc::new(Mutex::new(output));
    let output_task = tokio::spawn(copy_output(
        stdout,
        writer.clone(),
        wire::OUTPUT,
        context.clone(),
    ));
    let error_task = tokio::spawn(copy_output(stderr, writer.clone(), wire::STDERR, None));
    let mut input_task = tokio::spawn(async move {
        let mut requests = super::turn_params::ProxyInput::default();
        while let Some((kind, data)) = wire::read(&mut input).await? {
            match kind {
                wire::INPUT => {
                    let data = requests.filter(context.as_deref(), data)?;
                    stdin.write_all(&data).await?;
                }
                wire::EOF if data.is_empty() => {
                    stdin.shutdown().await?;
                    return Ok::<bool, Error>(true);
                }
                _ => return Err(Error::Protocol("invalid client frame")),
            }
        }
        Ok(false)
    });
    let status = tokio::select! {
        status = child.wait() => status?,
        closed = &mut input_task => {
            if !matches!(closed, Ok(Ok(true))) { let _ = child.kill().await; }
            child.wait().await?
        }
    };
    input_task.abort();
    output_task
        .await
        .map_err(|_| Error::Protocol("stdout task failed"))??;
    error_task
        .await
        .map_err(|_| Error::Protocol("stderr task failed"))??;
    wire::write(
        &mut *writer.lock().await,
        wire::EXIT,
        &status.code().unwrap_or(1).to_be_bytes(),
    )
    .await
}
pub async fn write_cached<R, W>(
    mut input: R,
    mut output: W,
    stdout: &[u8],
    stderr: &[u8],
    exit_code: i32,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    for chunk in stdout.chunks(wire::FRAME) {
        wire::write(&mut output, wire::OUTPUT, chunk).await?;
    }
    for chunk in stderr.chunks(wire::FRAME) {
        wire::write(&mut output, wire::STDERR, chunk).await?;
    }
    wire::write(&mut output, wire::EXIT, &exit_code.to_be_bytes()).await?;
    let _ = output.shutdown().await;
    // Give the client a brief window to finish sending wire::EOF and close cleanly
    // so fast cache hits do not race into EPIPE on the client's stdin half.
    let _ = tokio::time::timeout(std::time::Duration::from_millis(50), async {
        while matches!(wire::read(&mut input).await, Ok(Some(_))) {}
    })
    .await;
    Ok(())
}

async fn copy_output<R, W>(
    mut source: R,
    output: Arc<Mutex<W>>,
    kind: u8,
    context: Option<Arc<super::turn_params::Proxy>>,
) -> Result<()>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut replies = Vec::new();
    let mut chunk = vec![0; wire::FRAME];
    loop {
        let n = source.read(&mut chunk).await?;
        if n == 0 {
            return Ok(());
        }
        if let Some(ctx) = &context {
            ctx.output(&mut replies, &chunk[..n])?;
        }
        wire::write(&mut *output.lock().await, kind, &chunk[..n]).await?;
    }
}

pub async fn client(socket: &std::path::Path, request: NodeRequest) -> Result<i32> {
    let stream = UnixStream::connect(socket)
        .await
        .map_err(|e| Error::Unavailable(e.to_string()))?;
    let (read, mut write) = stream.into_split();
    super::json_line(&mut write, &request).await?;
    let mut read = tokio::io::BufReader::new(read);
    let ack = super::read_json(&mut read).await?;
    if ack["ok"] != true {
        return Err(Error::Remote(
            ack["error"].as_str().unwrap_or("bridge rejected").into(),
        ));
    }
    let sender = tokio::spawn(async move {
        let mut input = tokio::io::stdin();
        let mut bytes = vec![0; wire::FRAME];
        loop {
            let n = input.read(&mut bytes).await?;
            if n == 0 {
                wire::write(&mut write, wire::EOF, &[]).await?;
                break;
            }
            wire::write(&mut write, wire::INPUT, &bytes[..n]).await?;
        }
        Ok::<(), Error>(())
    });
    let mut stdout = tokio::io::stdout();
    let mut stderr = tokio::io::stderr();
    let result = loop {
        let Some((kind, bytes)) = wire::read(&mut read).await? else {
            break Err(Error::Protocol("bridge closed without exit status"));
        };
        match kind {
            wire::OUTPUT => {
                stdout.write_all(&bytes).await?;
                stdout.flush().await?;
            }
            wire::STDERR => {
                stderr.write_all(&bytes).await?;
                stderr.flush().await?;
            }
            wire::EXIT if bytes.len() == 4 => {
                break Ok(i32::from_be_bytes(
                    bytes
                        .try_into()
                        .map_err(|_| Error::Protocol("invalid exit status"))?,
                ));
            }
            _ => break Err(Error::Protocol("invalid server frame")),
        }
    };
    sender.abort();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn child_input_output_error_and_exit_are_preserved() {
        let (mut client, server_side) = tokio::io::duplex(4096);
        let (input, output) = tokio::io::split(server_side);
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "cat; printf diagnostic >&2; exit 17"]);
        let task = tokio::spawn(server(input, output, cmd, None));
        wire::write(&mut client, wire::INPUT, b"binary\0input")
            .await
            .unwrap();
        wire::write(&mut client, wire::EOF, &[]).await.unwrap();
        let mut out = vec![];
        let mut err = vec![];
        loop {
            let (kind, bytes) = wire::read(&mut client).await.unwrap().unwrap();
            match kind {
                wire::OUTPUT => out.extend(bytes),
                wire::STDERR => err.extend(bytes),
                wire::EXIT => {
                    assert_eq!(bytes, 17i32.to_be_bytes());
                    break;
                }
                _ => panic!("unexpected frame"),
            }
        }
        task.await.unwrap().unwrap();
        assert_eq!(out, b"binary\0input");
        assert_eq!(err, b"diagnostic");
    }

    #[tokio::test]
    async fn write_cached_preserves_chunked_output_stderr_and_exit_code() {
        let (mut client, server_side) = tokio::io::duplex(256 * 1024);
        let (input, output) = tokio::io::split(server_side);
        let payload = vec![b'x'; wire::FRAME + 17];
        let payload_copy = payload.clone();
        let task =
            tokio::spawn(
                async move { write_cached(input, output, &payload_copy, b"warn", 3).await },
            );
        let mut out = Vec::new();
        let mut err = Vec::new();
        let mut frames = 0usize;
        loop {
            let (kind, bytes) = wire::read(&mut client).await.unwrap().unwrap();
            match kind {
                wire::OUTPUT => {
                    frames += 1;
                    out.extend(bytes);
                }
                wire::STDERR => err.extend(bytes),
                wire::EXIT => {
                    assert_eq!(bytes, 3i32.to_be_bytes());
                    break;
                }
                _ => panic!("unexpected frame"),
            }
        }
        task.await.unwrap().unwrap();
        assert_eq!(frames, 2);
        assert_eq!(out, payload);
        assert_eq!(err, b"warn");
    }

    #[tokio::test]
    async fn standalone_parameters_are_private_to_the_active_proxy() {
        use serde_json::json;
        let thread = "11111111-2222-3333-4444-555555555555";
        let turns = super::super::turn_params::Turns::default();
        let (mut client, session) = tokio::io::duplex(4096);
        let (input, output) = tokio::io::split(session);
        let mut cmd = Command::new("sh");
        cmd.args([
            "-c",
            r#"IFS= read -r request
            printf '%s\n' "$request" >&2
            printf '%s\n' '{"id":4,"result":{"turn":{"id":"t"}}}'
            cat >/dev/null"#,
        ]);
        let proxy = turns.open("pane", Arc::new(tokio::sync::Notify::new()));
        let task = tokio::spawn(server(input, output, cmd, Some(proxy)));
        let params = json!({"provider":"pi","effort":"high"});
        let mut request = json!({"id":4,"method":"turn/start","params":{
            "threadId":thread, "input":[{"type":"text","text":"hello"}]
        }});
        let plain = request.clone();
        request["params"]["_kiteStandalone"] = params.clone();
        wire::write(&mut client, wire::INPUT, format!("{request}\n").as_bytes())
            .await
            .unwrap();
        let mut received = vec![];
        let mut response = vec![];
        while !received.ends_with(b"\n") || !response.ends_with(b"\n") {
            let (kind, bytes) = wire::read(&mut client).await.unwrap().unwrap();
            match kind {
                wire::STDERR => received.extend(bytes),
                wire::OUTPUT => response.extend(bytes),
                _ => panic!("unexpected bridge frame"),
            }
        }
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&received).unwrap(),
            plain
        );
        assert_eq!(turns.current("pane", thread), params);
        wire::write(&mut client, wire::EOF, &[]).await.unwrap();
        task.await.unwrap().unwrap();
        assert!(turns.current("pane", thread).is_null());
    }

    #[tokio::test]
    async fn server_with_input_wake_notifies_on_client_input_frames() {
        let (mut client, server_side) = tokio::io::duplex(4096);
        let (input, output) = tokio::io::split(server_side);
        let wake = Arc::new(tokio::sync::Notify::new());
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "cat >/dev/null"]);
        let task = tokio::spawn(server(
            input,
            output,
            cmd,
            Some(super::super::turn_params::Turns::default().open("test", wake.clone())),
        ));
        let notified = wake.notified();
        wire::write(&mut client, wire::INPUT, br#"{"method":"turn/start"}"#)
            .await
            .unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(2), notified)
            .await
            .expect("wire::INPUT should wake notification observer");
        wire::write(&mut client, wire::EOF, &[]).await.unwrap();
        let (kind, bytes) = wire::read(&mut client).await.unwrap().unwrap();
        assert_eq!(kind, wire::EXIT);
        assert_eq!(bytes, 0i32.to_be_bytes());
        task.await.unwrap().unwrap();
    }
}
