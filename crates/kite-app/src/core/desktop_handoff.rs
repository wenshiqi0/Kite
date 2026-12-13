//! Read-only desktop context capture for Chat <-> Desktop handoff.
//! Never auto-sends prompts or mutates desktop takeover state.
use super::*;
use serde::Deserialize;

pub const MAX_HANDOFF_SCREENSHOT_BYTES: usize = 2 * 1024 * 1024;
const MAX_HANDOFF_RESPONSE_BYTES: usize = 4 * 1024 * 1024;
const MAX_HANDOFF_BASE64_LEN: usize = 2_800_000;
const PNG_MAGIC: &[u8; 8] = b"\x89PNG\r\n\x1a\n";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DesktopHandoffContext {
    pub host_id: String,
    pub available: bool,
    pub reason: Option<String>,
    pub backend: String,
    pub display: Option<String>,
    pub active_window_title: Option<String>,
    pub width: u32,
    pub height: u32,
    pub screenshot_png: Option<Vec<u8>>,
    pub screenshot_sha256: Option<String>,
    pub captured_ms: i64,
}

#[derive(Deserialize)]
struct WireActiveWindow {
    #[allow(dead_code)]
    #[serde(default)]
    id: Option<String>,
    #[serde(default)]
    title: Option<String>,
}

#[derive(Deserialize)]
struct WireDesktopHandoff {
    available: bool,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    backend: Option<String>,
    #[serde(default)]
    display: Option<String>,
    #[serde(default)]
    active_window: Option<WireActiveWindow>,
    #[serde(default)]
    width: Option<u32>,
    #[serde(default)]
    height: Option<u32>,
    #[serde(default)]
    screenshot_png_base64: Option<String>,
    #[serde(default)]
    screenshot_sha256: Option<String>,
    captured_ms: i64,
}

fn sanitize_single_line(raw: &str, max_chars: usize) -> Option<String> {
    let cleaned: String = raw
        .chars()
        .map(|ch| if ch.is_control() { ' ' } else { ch })
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(trimmed.chars().take(max_chars).collect())
}

fn decode_base64_bounded(input: &str, max_bytes: usize) -> Result<Vec<u8>, AppError> {
    if input.len() > MAX_HANDOFF_BASE64_LEN {
        return Err(AppError::State(
            "desktop handoff screenshot too large".into(),
        ));
    }
    let clean: Vec<u8> = input
        .bytes()
        .filter(|b| !matches!(b, b'\r' | b'\n' | b' ' | b'\t'))
        .collect();
    if clean.is_empty() || !clean.len().is_multiple_of(4) {
        return Err(AppError::State(
            "invalid desktop handoff screenshot encoding".into(),
        ));
    }
    let padding = if clean.ends_with(b"==") {
        2
    } else if clean.ends_with(b"=") {
        1
    } else {
        0
    };
    let expected = (clean.len() / 4) * 3 - padding;
    if expected == 0 || expected > max_bytes {
        return Err(AppError::State(
            "desktop handoff screenshot too large".into(),
        ));
    }
    let mut out = Vec::with_capacity(expected);
    let val = |byte: u8| -> Option<u8> {
        match byte {
            b'A'..=b'Z' => Some(byte - b'A'),
            b'a'..=b'z' => Some(byte - b'a' + 26),
            b'0'..=b'9' => Some(byte - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let (chunks, _) = clean.as_chunks::<4>();
    let total_chunks = chunks.len();
    for (index, chunk) in chunks.iter().enumerate() {
        let last = index + 1 == total_chunks;
        let a = val(chunk[0])
            .ok_or_else(|| AppError::State("invalid desktop handoff screenshot encoding".into()))?;
        let b = val(chunk[1])
            .ok_or_else(|| AppError::State("invalid desktop handoff screenshot encoding".into()))?;
        if chunk[2] == b'=' {
            if !last || chunk[3] != b'=' || (b & 0x0f) != 0 {
                return Err(AppError::State(
                    "invalid desktop handoff screenshot encoding".into(),
                ));
            }
            out.push((a << 2) | (b >> 4));
            continue;
        }
        let c = val(chunk[2])
            .ok_or_else(|| AppError::State("invalid desktop handoff screenshot encoding".into()))?;
        out.push((a << 2) | (b >> 4));
        if chunk[3] == b'=' {
            if !last || (c & 0x03) != 0 {
                return Err(AppError::State(
                    "invalid desktop handoff screenshot encoding".into(),
                ));
            }
            out.push((b << 4) | (c >> 2));
            continue;
        }
        let d = val(chunk[3])
            .ok_or_else(|| AppError::State("invalid desktop handoff screenshot encoding".into()))?;
        out.push((b << 4) | (c >> 2));
        out.push((c << 6) | d);
    }
    Ok(out)
}

pub(crate) fn parse_handoff_response(
    host_id: String,
    bytes: &[u8],
) -> Result<DesktopHandoffContext, AppError> {
    if bytes.is_empty() || bytes.len() > MAX_HANDOFF_RESPONSE_BYTES {
        return Err(AppError::State(
            "invalid desktop handoff response size".into(),
        ));
    }
    let wire: WireDesktopHandoff = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid desktop handoff response".into()))?;
    if wire.captured_ms < 0 {
        return Err(AppError::State("invalid desktop handoff timestamp".into()));
    }
    let backend = wire.backend.unwrap_or_default();
    if backend.len() > 64 || backend.chars().any(char::is_control) {
        return Err(AppError::State("invalid desktop handoff backend".into()));
    }
    let reason = match wire.reason {
        Some(value) if !value.is_empty() => {
            if value.len() > 128
                || !value
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                return Err(AppError::State("invalid desktop handoff reason".into()));
            }
            Some(value)
        }
        _ => None,
    };
    let display = match wire.display {
        Some(value) if !value.is_empty() => {
            if value.len() > 128 || value.chars().any(char::is_control) {
                return Err(AppError::State("invalid desktop handoff display".into()));
            }
            Some(value)
        }
        _ => None,
    };
    let active_window_title = wire
        .active_window
        .and_then(|window| window.title)
        .and_then(|title| sanitize_single_line(&title, 160));
    let screenshot_sha256 = match wire.screenshot_sha256 {
        Some(sha) if !sha.is_empty() => {
            if sha.len() != 64 || !sha.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(AppError::State(
                    "invalid desktop handoff screenshot hash".into(),
                ));
            }
            Some(sha.to_ascii_lowercase())
        }
        _ => None,
    };
    let screenshot_png = if wire.available {
        match wire.screenshot_png_base64 {
            Some(encoded) if !encoded.is_empty() => {
                let decoded = decode_base64_bounded(&encoded, MAX_HANDOFF_SCREENSHOT_BYTES)?;
                if decoded.len() < PNG_MAGIC.len() || !decoded.starts_with(PNG_MAGIC) {
                    return Err(AppError::State(
                        "desktop handoff screenshot is not a PNG image".into(),
                    ));
                }
                Some(decoded)
            }
            _ => None,
        }
    } else {
        None
    };
    Ok(DesktopHandoffContext {
        host_id,
        available: wire.available,
        reason,
        backend,
        display,
        active_window_title: if wire.available {
            active_window_title
        } else {
            None
        },
        width: if wire.available {
            wire.width.unwrap_or(0)
        } else {
            0
        },
        height: if wire.available {
            wire.height.unwrap_or(0)
        } else {
            0
        },
        screenshot_png,
        screenshot_sha256: if wire.available {
            screenshot_sha256
        } else {
            None
        },
        captured_ms: wire.captured_ms,
    })
}

impl AppCore {
    pub async fn capture_desktop_handoff(
        self: &Arc<Self>,
        host_id: String,
    ) -> Result<DesktopHandoffContext, AppError> {
        let core = self.clone();
        dispatch(async move {
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "desktop handoff belongs to another host".into(),
                ));
            }
            let output = tokio::time::timeout(
                Duration::from_secs(25),
                connection
                    .ssh
                    .exec("\"$HOME/.local/bin/kite-node\" desktop-handoff", &[]),
            )
            .await
            .map_err(|_| AppError::State("desktop handoff timed out".into()))??;
            if output.exit_status != Some(0) {
                return Err(AppError::State(
                    "desktop handoff unavailable; check matching host version".into(),
                ));
            }
            parse_handoff_response(host_id, &output.stdout)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const SAMPLE_PNG_B64: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

    #[test]
    fn parses_available_handoff_snapshot_with_png_and_active_window() {
        let payload = serde_json::to_vec(&json!({
            "available": true,
            "backend": "x11",
            "display": ":10",
            "active_window": {
                "id": "0x123",
                "title": "  Firefox — Kite Docs\n",
                "x": 0,
                "y": 0,
                "width": 1920,
                "height": 1080
            },
            "width": 1920,
            "height": 1080,
            "screenshot_png_base64": SAMPLE_PNG_B64,
            "screenshot_sha256": "a".repeat(64),
            "captured_ms": 1733640000000i64
        }))
        .unwrap();
        let ctx = parse_handoff_response("host-1".into(), &payload).unwrap();
        assert_eq!(ctx.host_id, "host-1");
        assert!(ctx.available);
        assert_eq!(ctx.reason, None);
        assert_eq!(ctx.backend, "x11");
        assert_eq!(ctx.display.as_deref(), Some(":10"));
        assert_eq!(
            ctx.active_window_title.as_deref(),
            Some("Firefox — Kite Docs")
        );
        assert_eq!((ctx.width, ctx.height), (1920, 1080));
        let png = ctx.screenshot_png.expect("png decoded");
        assert!(png.starts_with(PNG_MAGIC));
        assert_eq!(ctx.screenshot_sha256, Some("a".repeat(64)));
        assert_eq!(ctx.captured_ms, 1733640000000);
    }

    #[test]
    fn parses_unavailable_handoff_gracefully_without_screenshot() {
        let payload = serde_json::to_vec(&json!({
            "available": false,
            "reason": "agent_desktop_actions_unavailable_on_macos",
            "backend": "macos",
            "captured_ms": 1733640000001i64
        }))
        .unwrap();
        let ctx = parse_handoff_response("mac-host".into(), &payload).unwrap();
        assert!(!ctx.available);
        assert_eq!(
            ctx.reason.as_deref(),
            Some("agent_desktop_actions_unavailable_on_macos")
        );
        assert_eq!(ctx.backend, "macos");
        assert!(ctx.screenshot_png.is_none());
        assert!(ctx.active_window_title.is_none());
        assert_eq!((ctx.width, ctx.height), (0, 0));
    }

    #[test]
    fn rejects_non_png_oversized_or_malformed_handoff_payloads() {
        // Non-PNG base64 ("hello world")
        let non_png = serde_json::to_vec(&json!({
            "available": true,
            "backend": "x11",
            "screenshot_png_base64": "aGVsbG8gd29ybGQ=",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_handoff_response("h".into(), &non_png).is_err());

        // Invalid base64
        let bad_b64 = serde_json::to_vec(&json!({
            "available": true,
            "backend": "x11",
            "screenshot_png_base64": "not*base64!",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_handoff_response("h".into(), &bad_b64).is_err());

        // Bad sha256
        let bad_sha = serde_json::to_vec(&json!({
            "available": true,
            "backend": "x11",
            "screenshot_sha256": "too-short",
            "captured_ms": 1
        }))
        .unwrap();
        assert!(parse_handoff_response("h".into(), &bad_sha).is_err());

        // Oversized screenshot (> 2 MiB)
        let huge = "A".repeat(MAX_HANDOFF_BASE64_LEN + 4);
        assert!(decode_base64_bounded(&huge, MAX_HANDOFF_SCREENSHOT_BYTES).is_err());

        // Negative timestamp
        let neg_ts = serde_json::to_vec(&json!({
            "available": false,
            "backend": "x11",
            "captured_ms": -5
        }))
        .unwrap();
        assert!(parse_handoff_response("h".into(), &neg_ts).is_err());
    }
}
