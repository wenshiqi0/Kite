//! Validated local desktop commands; Bun owns only X11/platform mechanics.
use super::*;
use base64::Engine;
use serde::{Deserialize, Serialize};

pub const MAX_IMAGE: u64 = 8 * 1024 * 1024;
pub const MAX_HANDOFF_IMAGE: usize = 2 * 1024 * 1024;
const MAX_HANDOFF_BASE64: usize = MAX_HANDOFF_IMAGE.div_ceil(3) * 4;
const MAX_HANDOFF_STDOUT: usize = 3 * 1024 * 1024 + 64 * 1024;

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Region {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Button {
    #[default]
    Left,
    Middle,
    Right,
}
fn window_limit() -> usize {
    16
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Status,
    Windows {
        #[serde(default = "window_limit")]
        limit: usize,
    },
    Screenshot {
        #[serde(default)]
        region: Option<Region>,
        #[serde(default)]
        known_sha256: Option<String>,
    },
    Move {
        x: u32,
        y: u32,
    },
    Click {
        x: u32,
        y: u32,
        #[serde(default)]
        button: Button,
    },
    Scroll {
        dx: i32,
        dy: i32,
        #[serde(default)]
        x: Option<u32>,
        #[serde(default)]
        y: Option<u32>,
    },
    Key {
        keys: Vec<String>,
    },
    Type {
        text: String,
    },
    Launch {
        argv: Vec<String>,
        #[serde(default)]
        cwd: Option<PathBuf>,
    },
}
impl Request {
    fn validate(&self) -> Result<()> {
        let valid = match self {
            Self::Windows { limit } => (1..=64).contains(limit),
            Self::Screenshot {
                region,
                known_sha256,
            } => {
                region.as_ref().is_none_or(|r| {
                    r.width > 0
                        && r.height > 0
                        && u64::from(r.width) * u64::from(r.height) <= 16_777_216
                }) && known_sha256
                    .as_ref()
                    .is_none_or(|sha| sha.len() == 64 && sha.bytes().all(|c| c.is_ascii_hexdigit()))
            }
            Self::Scroll { dx, dy, x, y } => {
                (-50..=50).contains(dx) && (-50..=50).contains(dy) && x.is_some() == y.is_some()
            }
            Self::Key { keys } => {
                !keys.is_empty()
                    && keys.len() <= 16
                    && keys.iter().all(|key| {
                        !key.is_empty()
                            && key.len() <= 128
                            && key.split('+').all(|symbol| {
                                !symbol.is_empty()
                                    && symbol
                                        .bytes()
                                        .all(|c| c.is_ascii_alphanumeric() || c == b'_')
                            })
                    })
            }
            Self::Type { text } => {
                text.chars().count() <= 512 && text.len() <= 2048 && !text.contains('\0')
            }
            Self::Launch { argv, cwd } => {
                !argv.is_empty()
                    && argv.len() <= 32
                    && argv.iter().map(String::len).sum::<usize>() <= 8192
                    && argv.iter().all(|s| !s.contains('\0'))
                    && !argv[0].is_empty()
                    && cwd.as_ref().is_none_or(|p| p.is_absolute())
            }
            _ => true,
        };
        if !valid {
            return Err(Error::Config(
                "invalid desktop parameters; run kite docs desktop/input",
            ));
        }
        Ok(())
    }
}
pub fn parse(value: Value) -> Result<Request> {
    let request: Request = serde_json::from_value(value.clone())
        .map_err(|_| Error::Config("invalid desktop request; run kite docs desktop/input"))?;
    let canonical = serde_json::to_value(&request)?;
    if value
        .as_object()
        .is_none_or(|o| o.keys().any(|k| canonical.get(k).is_none()))
    {
        return Err(Error::Config("unknown desktop parameter"));
    }
    request.validate()?;
    Ok(request)
}

pub async fn execute(config: &Config, request: Request) -> Result<Value> {
    request.validate()?;
    if cfg!(target_os = "macos") {
        return if matches!(request, Request::Status) {
            Ok(
                json!({"available":false,"reason":"agent_desktop_actions_unavailable_on_macos","backend":"macos"}),
            )
        } else {
            Err(Error::Config(
                "agent desktop actions are not supported on macOS; Sunshine streaming is separate",
            ))
        };
    }
    if config
        .environment
        .get("DISPLAY")
        .is_none_or(String::is_empty)
    {
        return if matches!(request, Request::Status) {
            Ok(json!({"available":false,"reason":"display_not_configured","backend":"x11"}))
        } else {
            Err(Error::Config("desktop display is not configured"))
        };
    }
    let directory = config
        .socket
        .parent()
        .ok_or(Error::Config("missing node directory"))?
        .join("desktop-artifacts");
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("desktop")
        .env_remove("DISPLAY")
        .env_remove("XAUTHORITY")
        .env_remove("DBUS_SESSION_BUS_ADDRESS")
        .envs(&config.environment)
        .env("KITE_DESKTOP_ARTIFACTS", directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let value: Value = tokio::time::timeout(Duration::from_secs(25), async {
        let mut child = command.spawn()?;
        let mut input = child
            .stdin
            .take()
            .ok_or(Error::Protocol("desktop input unavailable"))?;
        input.write_all(&serde_json::to_vec(&request)?).await?;
        input.shutdown().await?;
        drop(input);
        let mut bytes = Vec::new();
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("desktop output unavailable"))?
            .take(256 * 1024 + 1)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > 256 * 1024 {
            return Err(Error::Protocol("desktop result too large"));
        }
        if !child.wait().await?.success() {
            return Err(Error::Protocol("desktop adapter exited"));
        }
        Ok::<Value, Error>(serde_json::from_slice(&bytes)?)
    })
    .await
    .map_err(|_| Error::Protocol("desktop action timed out; inspect before retrying"))??;
    if value["ok"] != true {
        let code = value["error"].as_str().unwrap_or("desktop_adapter_failed");
        // The adapter reports bounded codes, never command arguments or typed text.
        if matches!(request, Request::Status)
            && matches!(
                code,
                "x11_unavailable" | "wayland_session_unsupported" | "libx11_missing"
            )
        {
            return Ok(json!({"available":false,"reason":code,"backend":"x11"}));
        }
        return Err(Error::Remote(format!(
            "desktop: {}",
            code.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .take(80)
                .collect::<String>()
        )));
    }
    Ok(value["result"].clone())
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

fn unavailable_handoff(reason: &str, backend: &str) -> Value {
    json!({
        "available": false,
        "reason": reason,
        "backend": backend,
        "captured_ms": now_ms(),
    })
}

fn validate_handoff_result(mut result: Value) -> Result<Value> {
    let Some(obj) = result.as_object_mut() else {
        return Err(Error::Protocol("invalid desktop handoff response"));
    };
    let available = obj
        .get("available")
        .and_then(Value::as_bool)
        .ok_or(Error::Protocol("desktop handoff missing availability"))?;
    if !obj.get("backend").is_some_and(Value::is_string) {
        obj.insert(
            "backend".into(),
            json!(if cfg!(target_os = "macos") {
                "macos"
            } else {
                "x11"
            }),
        );
    }
    if !obj.get("captured_ms").is_some_and(Value::is_i64) {
        obj.insert("captured_ms".into(), json!(now_ms()));
    }
    if let Some(encoded) = obj
        .get("screenshot_png_base64")
        .and_then(Value::as_str)
        .map(str::to_owned)
    {
        if !available || encoded.len() > MAX_HANDOFF_BASE64 {
            return Err(Error::Protocol("desktop handoff screenshot exceeds limit"));
        }
        let decoded = base64::engine::general_purpose::STANDARD
            .decode(encoded.as_bytes())
            .map_err(|_| Error::Protocol("invalid desktop handoff base64"))?;
        if decoded.len() > MAX_HANDOFF_IMAGE || !decoded.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(Error::Protocol("invalid desktop handoff PNG"));
        }
        let valid_sha = obj
            .get("screenshot_sha256")
            .and_then(Value::as_str)
            .is_some_and(|sha| {
                sha.len() == 64 && sha.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
            });
        if !valid_sha {
            return Err(Error::Protocol("invalid desktop handoff sha256"));
        }
    } else if obj
        .get("screenshot_png_base64")
        .is_some_and(|v| !v.is_null())
    {
        return Err(Error::Protocol("invalid desktop handoff screenshot field"));
    }
    Ok(result)
}

pub async fn handoff(config: &Config) -> Result<Value> {
    if cfg!(target_os = "macos") {
        return Ok(unavailable_handoff(
            "agent_desktop_actions_unavailable_on_macos",
            "macos",
        ));
    }
    if config
        .environment
        .get("DISPLAY")
        .is_none_or(String::is_empty)
    {
        return Ok(unavailable_handoff("display_not_configured", "x11"));
    }
    let directory = config
        .socket
        .parent()
        .ok_or(Error::Config("missing node directory"))?
        .join("desktop-artifacts");
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("desktop")
        .env_remove("DISPLAY")
        .env_remove("XAUTHORITY")
        .env_remove("DBUS_SESSION_BUS_ADDRESS")
        .envs(&config.environment)
        .env("KITE_DESKTOP_ARTIFACTS", directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let value: Value = tokio::time::timeout(Duration::from_secs(25), async {
        let mut child = command.spawn()?;
        let mut input = child
            .stdin
            .take()
            .ok_or(Error::Protocol("desktop input unavailable"))?;
        input
            .write_all(&serde_json::to_vec(&json!({"action": "handoff"}))?)
            .await?;
        input.shutdown().await?;
        drop(input);
        let mut bytes = Vec::new();
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("desktop output unavailable"))?
            .take((MAX_HANDOFF_STDOUT + 1) as u64)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > MAX_HANDOFF_STDOUT {
            return Err(Error::Protocol("desktop handoff result too large"));
        }
        if !child.wait().await?.success() {
            return Err(Error::Protocol("desktop adapter exited"));
        }
        Ok::<Value, Error>(serde_json::from_slice(&bytes)?)
    })
    .await
    .map_err(|_| Error::Protocol("desktop handoff timed out"))??;
    if value["ok"] != true {
        let code = value["error"].as_str().unwrap_or("desktop_adapter_failed");
        if matches!(
            code,
            "display_not_configured"
                | "x11_unavailable"
                | "wayland_session_unsupported"
                | "libx11_missing"
                | "unsupported_x11_architecture"
        ) {
            return Ok(unavailable_handoff(code, "x11"));
        }
        return Err(Error::Remote(format!(
            "desktop: {}",
            code.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .take(80)
                .collect::<String>()
        )));
    }
    validate_handoff_result(value["result"].clone())
}

pub fn image(socket: &Path, value: &Value) -> Result<Option<Vec<u8>>> {
    if value["unchanged"] == true || value.get("path").is_none() {
        return Ok(None);
    }
    let root = socket
        .parent()
        .ok_or(Error::Protocol("missing artifact root"))?
        .join("desktop-artifacts")
        .canonicalize()?;
    let file = Path::new(
        value["path"]
            .as_str()
            .ok_or(Error::Protocol("image path missing"))?,
    )
    .canonicalize()?;
    if file.parent() != Some(root.as_path())
        || !file
            .file_name()
            .is_some_and(|name| name.to_string_lossy().starts_with("shot-"))
    {
        return Err(Error::Protocol(
            "image is outside the private artifact directory",
        ));
    }
    let metadata = fs::metadata(&file)?;
    if !metadata.is_file() || metadata.len() > MAX_IMAGE {
        return Err(Error::Protocol("invalid desktop image size"));
    }
    let bytes = fs::read(file)?;
    if !bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Err(Error::Protocol("desktop image is not PNG"));
    }
    Ok(Some(bytes))
}

pub struct Cli {
    pub request: Request,
    pub output: Option<PathBuf>,
}
pub fn cli(args: &[String]) -> Result<Cli> {
    let action = args.first().map(String::as_str).unwrap_or("status");
    let mut value = json!({"action":action});
    let number = |index: usize| -> Result<i64> {
        args.get(index)
            .and_then(|s| s.parse().ok())
            .ok_or(Error::Config(
                "desktop coordinate/count is missing or invalid",
            ))
    };
    let mut output = None;
    match action {
        "status" if args.len() <= 1 => {}
        "windows" if args.len() <= 2 => {
            if args.len() == 2 {
                value["limit"] = json!(number(1)?);
            }
        }
        "move" if args.len() == 3 => {
            value["x"] = json!(number(1)?);
            value["y"] = json!(number(2)?);
        }
        "click" if args.len() == 3 || args.len() == 4 => {
            value["x"] = json!(number(1)?);
            value["y"] = json!(number(2)?);
            if let Some(button) = args.get(3) {
                value["button"] = json!(button);
            }
        }
        "scroll" if args.len() == 3 || args.len() == 6 => {
            value["dx"] = json!(number(1)?);
            value["dy"] = json!(number(2)?);
            if args.len() == 6 {
                if args[3] != "--at" {
                    return Err(Error::Config("scroll accepts --at X Y"));
                }
                value["x"] = json!(number(4)?);
                value["y"] = json!(number(5)?);
            }
        }
        "key" => value["keys"] = json!(&args[1..]),
        "type" if args.len() == 2 && args[1] == "--stdin" => {
            use std::io::Read;
            let mut text = String::new();
            std::io::stdin().take(2049).read_to_string(&mut text)?;
            value["text"] = json!(text);
        }
        "launch" => {
            let mut start = 1;
            if args.get(start).map(String::as_str) == Some("--cwd") {
                start += 1;
                let path = args
                    .get(start)
                    .ok_or(Error::Config("launch requires a cwd"))?;
                value["cwd"] = json!(std::env::current_dir()?.join(path));
                start += 1;
            }
            if args.get(start).map(String::as_str) != Some("--") {
                return Err(Error::Config("launch requires -- followed by an argv"));
            }
            value["argv"] = json!(&args[start + 1..]);
        }
        "screenshot" => {
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--region" => {
                        value["region"] = json!({"x":number(i+1)?,"y":number(i+2)?,"width":number(i+3)?,"height":number(i+4)?});
                        i += 5;
                    }
                    "--known-sha256" => {
                        i += 1;
                        value["known_sha256"] = json!(
                            args.get(i)
                                .ok_or(Error::Config("missing screenshot hash"))?
                        );
                        i += 1;
                    }
                    "--output" => {
                        i += 1;
                        output = Some(PathBuf::from(
                            args.get(i)
                                .ok_or(Error::Config("missing screenshot destination"))?,
                        ));
                        i += 1;
                    }
                    _ => return Err(Error::Config("unknown screenshot option")),
                }
            }
        }
        _ => {
            return Err(Error::Config(
                "unknown desktop command; run kite docs desktop",
            ));
        }
    }
    Ok(Cli {
        request: parse(value)?,
        output,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn malformed_actions_and_option_injection_never_reach_the_adapter() {
        for value in [
            json!({"action":"shell","command":"bad"}),
            json!({"action":"status","command":"bad"}),
            json!({"action":"key","keys":["--window"]}),
            json!({"action":"scroll","dx":0,"dy":51}),
            json!({"action":"scroll","dx":0,"dy":1,"x":2}),
            json!({"action":"launch","argv":["app"],"cwd":"relative"}),
        ] {
            assert!(parse(value).is_err());
        }
        assert!(parse(json!({"action":"type","text":"test\n你好"})).is_ok());
    }
    #[tokio::test]
    async fn an_unconfigured_desktop_is_not_a_healthy_desktop() {
        let root = tempfile::tempdir().unwrap();
        let config = super::super::tests::config(root.path());
        assert_eq!(
            execute(&config, Request::Status).await.unwrap()["available"],
            false
        );
        let snap = handoff(&config).await.unwrap();
        assert_eq!(snap["available"], false);
        assert_eq!(snap["reason"], "display_not_configured");
        assert_eq!(snap["backend"], "x11");
        assert!(snap["captured_ms"].as_i64().is_some_and(|ms| ms > 0));
        assert!(
            execute(&config, Request::Move { x: 1, y: 1 })
                .await
                .is_err()
        );
    }
    #[test]
    fn desktop_handoff_validates_png_magic_sha256_and_size_bounds() {
        let valid_png = b"\x89PNG\r\n\x1a\nfake-body";
        let valid_b64 = base64::engine::general_purpose::STANDARD.encode(valid_png);
        let ok = validate_handoff_result(json!({
            "available": true,
            "backend": "x11",
            "display": ":10",
            "width": 1280,
            "height": 720,
            "active_window": {"id": "0x1", "title": "Terminal", "x": 0, "y": 0, "width": 800, "height": 600},
            "screenshot_png_base64": valid_b64,
            "screenshot_sha256": "a".repeat(64),
            "captured_ms": 12345
        }))
        .unwrap();
        assert_eq!(ok["available"], true);
        assert_eq!(ok["active_window"]["title"], "Terminal");

        // Reject non-PNG bytes
        let bad_png = base64::engine::general_purpose::STANDARD.encode(b"not-a-png");
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": bad_png,
                "screenshot_sha256": "a".repeat(64),
                "captured_ms": 12345
            }))
            .is_err()
        );

        // Reject oversized PNG (> 2 MiB)
        let mut huge = b"\x89PNG\r\n\x1a\n".to_vec();
        huge.resize(MAX_HANDOFF_IMAGE + 1, 0);
        let huge_b64 = base64::engine::general_purpose::STANDARD.encode(&huge);
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": huge_b64,
                "screenshot_sha256": "a".repeat(64),
                "captured_ms": 12345
            }))
            .is_err()
        );

        // Reject invalid sha256
        assert!(
            validate_handoff_result(json!({
                "available": true,
                "backend": "x11",
                "screenshot_png_base64": valid_b64,
                "screenshot_sha256": "not-hex",
                "captured_ms": 12345
            }))
            .is_err()
        );
    }

    #[tokio::test]
    async fn host_node_handoff_wire_round_trips_through_core_parser() {
        let root = tempfile::tempdir().unwrap();
        let config = super::super::tests::config(root.path());

        // Unavailable handoff produced by host_node::desktop::handoff parses cleanly in Core.
        let unavailable_value = handoff(&config).await.unwrap();
        let unavailable_bytes = serde_json::to_vec(&unavailable_value).unwrap();
        let unavailable_ctx =
            crate::core::parse_handoff_response("host-1".into(), &unavailable_bytes).unwrap();
        assert_eq!(unavailable_ctx.host_id, "host-1");
        assert!(!unavailable_ctx.available);
        assert!(unavailable_ctx.screenshot_png.is_none());
        assert!(unavailable_ctx.reason.is_some());

        // Validated available handoff wire payload round-trips byte-for-byte into Core.
        let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
        let encoded = base64::engine::general_purpose::STANDARD.encode(png);
        let validated = validate_handoff_result(json!({
            "available": true,
            "backend": "x11",
            "display": ":10",
            "active_window": {
                "id": "0x100",
                "title": "Code — Kite",
                "x": 10,
                "y": 20,
                "width": 1920,
                "height": 1080
            },
            "width": 1920,
            "height": 1080,
            "screenshot_png_base64": encoded,
            "screenshot_sha256": "c".repeat(64),
            "captured_ms": 1733640000123i64
        }))
        .unwrap();
        let wire_bytes = serde_json::to_vec(&validated).unwrap();
        let ctx = crate::core::parse_handoff_response("host-1".into(), &wire_bytes).unwrap();
        assert!(ctx.available);
        assert_eq!(ctx.backend, "x11");
        assert_eq!(ctx.display.as_deref(), Some(":10"));
        assert_eq!(ctx.active_window_title.as_deref(), Some("Code — Kite"));
        assert_eq!((ctx.width, ctx.height), (1920, 1080));
        assert_eq!(ctx.screenshot_png.as_deref(), Some(png.as_slice()));
        assert_eq!(ctx.screenshot_sha256, Some("c".repeat(64)));
        assert_eq!(ctx.captured_ms, 1733640000123);
    }
}
