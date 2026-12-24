//! Bounded reads of the selected provider session, through the existing SSH connection.
use crate::{Block, Item, fingerprint, interaction::StreamedMessage, parse_history};
use kite_ssh::Session;
use kite_terminal::api::AgentSession;
use serde::{Deserialize, Serialize};
use std::{sync::Arc, time::Duration};

#[derive(Clone, Debug, Default, serde::Deserialize)]
pub struct Page {
    pub start: String,
    pub end: String,
    pub has_older: bool,
    pub has_newer: bool,
    pub controls_stamp: Option<String>,
    #[serde(default)]
    pub controls_unchanged: bool,
    pub anchor: Option<String>,
    #[serde(default)]
    pub reset: bool,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub struct HistoryCursor {
    end: String,
    anchor: String,
    controls_stamp: String,
}

#[derive(Clone, Debug, Deserialize)]
pub struct HistoryNotice {
    pub stamp: String,
    pub reference: AgentSession,
    receipt: Option<HistoryReceipt>,
}

#[derive(Clone, Debug, Deserialize)]
struct HistoryReceipt {
    base: HistoryCursor,
    page: Page,
    items: Vec<ReceiptItem>,
    controls: String,
}

#[derive(Clone, Debug, Deserialize)]
struct ReceiptItem {
    id: String,
    offset: u64,
    text_hash: String,
    intermediate: bool,
    source_fingerprint: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HistoryCapabilities {
    pub claude_projection: bool,
    pub native_codex: bool,
    pub anchor: bool,
}

impl HistoryCapabilities {
    pub fn from_node(node: &serde_json::Value) -> Self {
        Self {
            claude_projection: node["historyProjectionApi"] == 1,
            native_codex: node["historyNativeApi"] == 1,
            anchor: node["historyAnchorApi"] == 1,
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct History {
    pub key: String,
    pub stamp: String,
    pub available: bool,
    pub source_pending: bool,
    pub problem: String,
    pub items: Vec<Item>,
    pub async_input: crate::async_input::History,
    pub page: Option<Page>,
    pub positions: std::collections::BTreeMap<String, (u64, u32)>,
    pub capabilities: Option<HistoryCapabilities>,
}

impl History {
    pub fn receipt_cursor(&self) -> Option<HistoryCursor> {
        let page = self.page.as_ref()?;
        let cursor = HistoryCursor {
            end: page.end.clone(),
            anchor: page.anchor.clone()?,
            controls_stamp: page.controls_stamp.clone()?,
        };
        (self.available
            && position(&cursor.end).is_some()
            && is_digest(&cursor.anchor)
            && is_digest(&cursor.controls_stamp))
        .then_some(cursor)
    }
}

fn is_digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn position(cursor: &str) -> Option<[u64; 4]> {
    if cursor.len() > 128 || !cursor.bytes().all(|b| b.is_ascii_digit() || b == b':') {
        return None;
    }
    let mut parts = cursor.split(':').map(str::parse);
    let result = [
        parts.next()?.ok()?,
        parts.next()?.ok()?,
        parts.next()?.ok()?,
        parts.next()?.ok()?,
    ];
    (parts.next().is_none() && result[2] <= result[3]).then_some(result)
}

impl HistoryNotice {
    pub fn has_receipt(&self) -> bool {
        self.receipt.is_some()
    }

    /// Confirm complete persisted records only when every body agrees with the
    /// local stream. Keep the existing paginated fetch for any discrepancy.
    pub fn confirm(
        &self,
        reference: &AgentSession,
        previous: &History,
        streamed: &[StreamedMessage],
    ) -> Option<Arc<History>> {
        let receipt = self.receipt.as_ref()?;
        let base = previous.receipt_cursor()?;
        let page = &receipt.page;
        if &self.reference != reference
            || previous.key != key(reference)
            || base != receipt.base
            || self.stamp.is_empty()
            || self.stamp.len() > 256
            || receipt.items.len() > 64
            || receipt.controls.len() > 1024 * 1024
            || page.has_newer
            || page.reset
            || !page.anchor.as_deref().is_some_and(is_digest)
        {
            return None;
        }
        let [dev, inode, start, size] = position(&base.end)?;
        let [page_dev, page_inode, page_start, page_size] = position(&page.start)?;
        let [end_dev, end_inode, end, end_size] = position(&page.end)?;
        if (page_dev, page_inode, page_start) != (dev, inode, start)
            || (end_dev, end_inode, end_size) != (dev, inode, page_size)
            || page_size <= size
            || end < start
        {
            return None;
        }
        if !page.controls_unchanged
            && page.controls_stamp.as_deref() != Some(fingerprint(&receipt.controls).as_str())
        {
            return None;
        }
        let input = decode_controls(
            reference,
            Some(previous),
            Some(page),
            receipt.controls.as_bytes(),
        )?;
        let mut records = Vec::new();
        let mut next_offset = start;
        for row in &receipt.items {
            if row.offset < next_offset || row.offset >= end {
                return None;
            }
            next_offset = row.offset + 1;
            let message = streamed.iter().find(|message| {
                message.id == row.id
                    && message.intermediate == row.intermediate
                    && fingerprint(&message.text) == row.text_hash
            })?;
            let record = serde_json::json!({
                "type": "response_item",
                "_kite_offset": row.offset,
                "payload": {
                    "type": "message",
                    "role": "assistant",
                    "id": row.id,
                    "phase": if row.intermediate { "commentary" } else { "final_answer" },
                    "_kite_content_fingerprint": row.source_fingerprint,
                    "content": [{"type": "text", "text": message.text}],
                }
            });
            serde_json::to_writer(&mut records, &record).ok()?;
            records.push(b'\n');
        }
        let items = parse_history(&reference.agent, &records);
        if !receipt
            .items
            .iter()
            .all(|row| items.iter().any(|item| item.id == row.id))
        {
            return None;
        }
        Some(Arc::new(History {
            key: previous.key.clone(),
            stamp: self.stamp.clone(),
            available: true,
            items,
            async_input: input,
            page: Some(page.clone()),
            positions: record_positions(&records),
            capabilities: previous.capabilities,
            ..History::default()
        }))
    }
}

pub fn key(reference: &AgentSession) -> String {
    // Keep the original on-disk namespace for the history and settings keys.
    let source = match (
        reference.source.as_str(),
        reference.agent.as_str(),
        reference.kind.as_str(),
    ) {
        ("kite:codex", "codex", "id") => "herdr:codex",
        ("kite:claude", "claude", "id") => "herdr:claude",
        _ => &reference.source,
    };
    crate::fingerprint(&format!(
        "{}:{}:{}:{}",
        source, reference.agent, reference.kind, reference.value
    ))
}

pub async fn read(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
) -> Arc<History> {
    request(ssh, reference, previous, None, Window::Legacy, false, None).await
}

/// Foreground viewport only. Other history consumers need a standalone page.
pub async fn follow(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    window: bool,
    compact: bool,
) -> Arc<History> {
    let window = if window {
        Window::Follow
    } else {
        Window::Legacy
    };
    request(ssh, reference, previous, None, window, compact, None).await
}

/// Only follow a cursor across a disconnect when this connection can check
/// the old anchor. Otherwise a changed source must supply a recent page.
pub async fn resume(
    ssh: &Session,
    reference: &AgentSession,
    previous: Arc<History>,
    window: bool,
    compact: bool,
    current: HistoryCapabilities,
) -> Arc<History> {
    let window = if window && compact && current.anchor && previous.receipt_cursor().is_some() {
        Window::Follow
    } else if window {
        Window::Recent
    } else {
        Window::Legacy
    };
    request(
        ssh,
        reference,
        Some(previous),
        None,
        window,
        compact,
        Some(current),
    )
    .await
}

pub async fn page(
    ssh: &Session,
    reference: &AgentSession,
    cursor: &str,
    newer: bool,
) -> Arc<History> {
    older_page(ssh, reference, cursor, newer, false, false).await
}

pub async fn older_page(
    ssh: &Session,
    reference: &AgentSession,
    cursor: &str,
    newer: bool,
    window: bool,
    compact: bool,
) -> Arc<History> {
    if !crate::providers::registered(&reference.agent)
        || cursor.len() > 128
        || !cursor.bytes().all(|c| c.is_ascii_digit() || c == b':')
    {
        return Arc::new(History::default());
    }
    let window = if window {
        Window::Recent
    } else {
        Window::Legacy
    };
    request(
        ssh,
        reference,
        None,
        Some((cursor, newer)),
        window,
        compact,
        None,
    )
    .await
}

enum Window {
    Legacy,
    Recent,
    Follow,
}

async fn request(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    page: Option<(&str, bool)>,
    window: Window,
    compact: bool,
    current: Option<HistoryCapabilities>,
) -> Arc<History> {
    let cache_key = key(reference);
    let previous = previous.filter(|p| p.key == cache_key);
    let capabilities =
        current.or_else(|| previous.as_ref().and_then(|history| history.capabilities));
    let cursor = match window {
        Window::Legacy => None,
        Window::Recent => Some("latest"),
        Window::Follow => Some(
            previous
                .as_ref()
                .and_then(|h| h.page.as_ref())
                .map(|p| p.end.as_str())
                .filter(|v| {
                    v.len() <= 128
                        && v.split(':').count() == 4
                        && v.split(':').all(|p| p.parse::<u64>().is_ok())
                })
                .unwrap_or("latest"),
        ),
    };
    let mut window_args = cursor
        .map(|cursor| format!(" --history-window {}", crate::composer::quote(cursor)))
        .unwrap_or_default();
    if compact {
        window_args.push_str(" --lazy-tool-details");
    }
    if cursor.is_some_and(|end| end != "latest")
        && capabilities.is_none_or(|caps| caps.anchor)
        && let Some(anchor) = previous
            .as_ref()
            .and_then(|h| h.page.as_ref())
            .and_then(|p| p.anchor.as_deref())
            .filter(|s| is_digest(s))
    {
        window_args.push_str(&format!(
            " --history-anchor {}",
            crate::composer::quote(anchor)
        ));
    }
    if compact && page.is_none() {
        let stamp = previous
            .as_ref()
            .and_then(|history| history.page.as_ref())
            .and_then(|page| page.controls_stamp.as_deref())
            .unwrap_or_default();
        window_args.push_str(&format!(
            " --known-controls {}",
            crate::composer::quote(stamp)
        ));
    }
    if crate::providers::harness_owner(&reference.agent) {
        if reference.source != "kite:harness"
            || reference.kind != "id"
            || reference.value.len() != 36
            || !reference
                .value
                .bytes()
                .all(|c| c.is_ascii_hexdigit() || c == b'-')
        {
            return unavailable(&cache_key, "invalid harness history reference".into());
        }
        let mut command = format!(
            "harness-history --thread {}",
            crate::composer::quote(&reference.value)
        );
        command.push_str(&window_args);
        if let Some(old) = &previous {
            command.push_str(&format!(" --name {}", crate::composer::quote(&old.stamp)));
        }
        if let Some((cursor, newer)) = page {
            command.push_str(&format!(
                " --{} {}",
                if newer { "after" } else { "before" },
                crate::composer::quote(cursor)
            ));
        }
        let output = match tokio::time::timeout(
            Duration::from_secs(30),
            ssh.exec(&crate::composer::helper_command(&command), &[]),
        )
        .await
        {
            Ok(Ok(output)) => output,
            _ => return unavailable(&cache_key, "harness history request failed".into()),
        };
        let mut result = response(reference, previous, output);
        if result.capabilities != capabilities {
            Arc::make_mut(&mut result).capabilities = capabilities;
        }
        return result;
    }
    if !matches!(reference.agent.as_str(), "claude" | "codex")
        || !matches!(reference.kind.as_str(), "id" | "path")
    {
        return Arc::new(History::default());
    }
    let value = &reference.value;
    if value.is_empty() || value.len() > 1024 || value.contains(['\0', '\n', '\r']) {
        return Arc::new(History::default());
    }
    if reference.kind == "id"
        && !value
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
    {
        return Arc::new(History::default());
    }
    let quote = |s: &str| format!("'{}'", s.replace('\'', "'\\''"));
    let page_args = page
        .map(|(cursor, newer)| {
            format!(
                " --{} {}",
                if newer { "after" } else { "before" },
                quote(cursor)
            )
        })
        .unwrap_or_default();
    // Codex uses the existing history command. Claude projection is optional:
    // an older host still supplies its original JSONL history without new flags.
    let capabilities = if let Some(value) = capabilities {
        value
    } else {
        match tokio::time::timeout(Duration::from_secs(5), crate::composer::require_node(ssh)).await
        {
            Ok(Ok(info)) => HistoryCapabilities::from_node(&info),
            _ => HistoryCapabilities::default(),
        }
    };
    let claude_projection = reference.agent == "claude" && capabilities.claude_projection;
    let script = format!(
        r#"set -eu
provider={provider}
kind={kind}
value={value}
cached={cached}
archive=
pending_or_native() {{
  if test "$provider" = codex && test "$kind" = id && test "{native_codex}" = true; then
    "$HOME/.local/bin/kite-node" backend history --thread "$value" --name "$cached" --compressed{page_args}
  else
    printf 'kite-history-pending-v1\n'
  fi
}}
if test "$provider" = claude; then
  root="${{CLAUDE_CONFIG_DIR:-$HOME/.claude}}/projects"
  pattern="$value.jsonl"
else
  codex_home="${{CODEX_HOME:-$HOME/.codex}}"
  root="$codex_home/sessions"
  archive="$codex_home/archived_sessions"
  pattern="rollout-*-$value.jsonl"
fi
if ! test -d "$root" && ! test -d "$archive"; then pending_or_native; exit 0; fi
if test -d "$root"; then root=$(readlink -f "$root"); fi
if test -d "$archive"; then archive=$(readlink -f "$archive"); fi
if test "$kind" = path; then
  file=$(readlink -f "$value")
  case "$file" in "$root"/*.jsonl) ;; "$archive"/*.jsonl) test -n "$archive";; *) exit 2;; esac
else
  files=$(for dir in "$root" "$archive"; do
    if test -d "$dir"; then find "$dir" -maxdepth 6 -type f -name "$pattern" -print; fi
  done | head -n 2)
  count=$(printf '%s\n' "$files" | grep -c . || true)
  if test "$count" = 0; then pending_or_native; exit 0; fi
  test "$count" = 1
  file=$files
fi
if ! test -f "$file"; then printf 'kite-history-pending-v1\n'; exit 0; fi
file_stat=$(stat -c '%d:%i:%s:%y' "$file")
stamp="$file_stat:media-v4:{claude_projection}"
case "$provider:$cached" in
  codex:*:media-v3)
    # A receipt uses the Node's nanosecond stamp. Compare the same snapshot
    # when reconnecting through the rollout-file reader.
    modified=${{file_stat#*:*:*:}}
    nanos=$(date -d "$modified" '+%s%N' 2>/dev/null) || nanos=
    if test -n "$nanos" && test "${{file_stat%"$modified"}}$nanos:media-v3" = "$cached"; then
      stamp=$cached
    fi
    ;;
esac
printf 'kite-history-v1\n%s\n' "$stamp"
if test "$stamp" = "$cached"; then exit 0; fi
if test "$provider" = codex; then
  "$HOME/.local/bin/kite-node" backend history --compressed --file "$file"{page_args}
elif test "{claude_projection}" = true; then
  "$HOME/.local/bin/kite-node" backend history --compressed --provider claude --file "$file"{page_args}
else
  tail -c 2097152 "$file"
fi
"#,
        provider = quote(&reference.agent),
        kind = quote(&reference.kind),
        value = quote(value),
        cached = quote(previous.as_ref().map(|p| p.stamp.as_str()).unwrap_or("")),
        page_args = format!("{page_args}{window_args}"),
        claude_projection = claude_projection,
        native_codex = capabilities.native_codex,
    );
    let output = match tokio::time::timeout(
        Duration::from_secs(30),
        ssh.exec("/bin/sh -s", script.as_bytes()),
    )
    .await
    {
        Ok(Ok(output)) => output,
        Ok(Err(error)) => return unavailable(&cache_key, format!("history transport: {error}")),
        Err(_) => return unavailable(&cache_key, "history request timed out".into()),
    };
    let mut result = response(reference, previous, output);
    if result.capabilities != Some(capabilities) {
        Arc::make_mut(&mut result).capabilities = Some(capabilities);
    }
    result
}

fn unavailable(key: &str, problem: String) -> Arc<History> {
    Arc::new(History {
        key: key.into(),
        problem,
        ..History::default()
    })
}

fn response(
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    output: kite_ssh::ExecOutput,
) -> Arc<History> {
    let cache_key = key(reference);
    if output.exit_status != Some(0) || output.stdout.len() > 4 * 1024 * 1024 {
        let reason: String = String::from_utf8_lossy(&output.stderr)
            .chars()
            .take(512)
            .collect();
        return unavailable(
            &cache_key,
            format!(
                "history source read failed (exit {:?}, {} bytes): {}",
                output.exit_status,
                output.stdout.len(),
                reason.trim()
            ),
        );
    }
    if output.stdout == b"kite-history-pending-v1\n" {
        return Arc::new(History {
            key: cache_key,
            source_pending: true,
            ..History::default()
        });
    }
    let mut lines = output.stdout.splitn(3, |b| *b == b'\n');
    if lines.next() != Some(b"kite-history-v1".as_slice()) {
        return unavailable(&cache_key, "invalid history response header".into());
    }
    let Some(stamp) = lines.next().and_then(|b| std::str::from_utf8(b).ok()) else {
        return unavailable(&cache_key, "invalid history source stamp".into());
    };
    if let Some(previous) = &previous
        && previous.stamp == stamp
    {
        return previous.clone();
    }
    let bytes = lines.next().unwrap_or_default();
    let projected = crate::providers::managed(&reference.agent)
        || reference.agent == "claude" && bytes.starts_with(&[0x1f, 0x8b]);
    let decoded;
    let bytes = if projected {
        let Some(value) = decode_history(bytes) else {
            return unavailable(&cache_key, "invalid compressed history response".into());
        };
        decoded = value;
        decoded.as_slice()
    } else {
        bytes
    };
    let (controls, bytes, page) = if projected {
        let Some(parts) = codex_projection(bytes) else {
            return unavailable(&cache_key, "invalid provider history projection".into());
        };
        let Some((page, display)) = display_page(parts.1) else {
            return unavailable(&cache_key, "invalid history page".into());
        };
        (parts.0, display, Some(page))
    } else {
        (&b""[..], bytes, None)
    };
    let Some(async_input) =
        decode_controls(reference, previous.as_deref(), page.as_ref(), controls)
    else {
        return unavailable(
            &cache_key,
            "history controls did not match cached data".into(),
        );
    };
    Arc::new(History {
        key: cache_key,
        stamp: stamp.into(),
        available: true,
        source_pending: false,
        problem: String::new(),
        items: parse_history(&reference.agent, bytes),
        async_input,
        positions: record_positions(bytes),
        page,
        capabilities: None,
    })
}

fn decode_controls(
    reference: &AgentSession,
    previous: Option<&History>,
    page: Option<&Page>,
    controls: &[u8],
) -> Option<crate::async_input::History> {
    if let Some(page) = page.filter(|p| p.controls_unchanged) {
        let stamp = page.controls_stamp.as_ref()?;
        let previous = previous.filter(|h| {
            controls.is_empty()
                && h.page.as_ref().and_then(|old| old.controls_stamp.as_ref()) == Some(stamp)
        })?;
        return Some(previous.async_input.clone());
    }
    Some(if reference.agent == "claude" {
        Default::default()
    } else {
        crate::async_input::history(&reference.value, controls)
    })
}

fn decode_history(bytes: &[u8]) -> Option<Vec<u8>> {
    use std::io::Read;
    let decoder = flate2::read::GzDecoder::new(bytes);
    let mut output = Vec::new();
    decoder
        .take(4 * 1024 * 1024 + 1)
        .read_to_end(&mut output)
        .ok()?;
    (output.len() <= 4 * 1024 * 1024).then_some(output)
}

fn display_page(bytes: &[u8]) -> Option<(Page, &[u8])> {
    let split = bytes.iter().position(|c| *c == b'\n')?;
    let value: serde_json::Value = serde_json::from_slice(&bytes[..split]).ok()?;
    if value["type"] != "kite_history_page" {
        return None;
    }
    let page: Page = serde_json::from_value(value).ok()?;
    if page.start.len() > 128 || page.end.len() > 128 {
        return None;
    }
    Some((page, &bytes[split + 1..]))
}

fn codex_projection(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let mut parts = bytes.splitn(3, |b| *b == b'\n');
    if parts.next()? != b"kite-codex-history-v2" {
        return None;
    }
    let size = std::str::from_utf8(parts.next()?)
        .ok()?
        .parse::<usize>()
        .ok()?;
    let body = parts.next()?;
    if size > 1024 * 1024 || size > body.len() {
        return None;
    }
    Some(body.split_at(size))
}

/// Merge chronological pages, retaining tool details split across a page boundary.
pub fn merge_item(older: &Item, newer: &Item) -> Item {
    let mut next = newer.clone();
    next.inherit_skill_labels(older);
    if next.question_replies().next().is_none() {
        next.blocks
            .extend(older.question_replies().cloned().map(Block::QuestionReply));
    }
    if let (Some(old), Some(new)) = (older.tool(), next.tool_mut()) {
        if new.name == "tool" {
            new.name = old.name.clone();
        }
        if new.arguments.is_empty() && new.arguments_file.is_none() {
            new.arguments = old.arguments.clone();
            new.arguments_file = old.arguments_file.clone();
        }
        if !new.complete && old.complete {
            new.output = old.output.clone();
            new.output_file = old.output_file.clone();
        }
        new.complete |= old.complete;
        new.failed |= old.failed;
        new.computer |= old.computer;
    }
    next
}

pub fn merge(older: &[Item], newer: &[Item]) -> Vec<Item> {
    let mut result = older.to_vec();
    let mut positions: std::collections::BTreeMap<_, _> = result
        .iter()
        .enumerate()
        .map(|(i, m)| (m.id.clone(), i))
        .collect();
    for incoming in newer {
        if let Some(&i) = positions.get(&incoming.id) {
            result[i] = merge_item(&result[i], incoming);
        } else {
            positions.insert(incoming.id.clone(), result.len());
            result.push(incoming.clone());
        }
    }
    result
}

fn record_positions(bytes: &[u8]) -> std::collections::BTreeMap<String, (u64, u32)> {
    use serde_json::Value;
    let mut result = std::collections::BTreeMap::new();
    for line in bytes.split(|b| *b == b'\n') {
        let Ok(mut value) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        let Some(offset) = value
            .as_object_mut()
            .and_then(|v| v.remove("_kite_offset"))
            .and_then(|v| v.as_u64())
        else {
            continue;
        };
        if matches!(value["type"].as_str(), Some("user" | "assistant")) {
            for (rank, item) in parse_history("claude", value.to_string().as_bytes())
                .into_iter()
                .enumerate()
            {
                result
                    .entry(item.id)
                    .and_modify(|old| *old = std::cmp::min(*old, (offset, rank as u32)))
                    .or_insert((offset, rank as u32));
            }
            continue;
        }
        let p = &value["payload"];
        let id = if let Some(id) = crate::turn_error_id(&value) {
            id
        } else if p["type"] == "message" || p["type"] == "image_generation_call" {
            p["id"]
                .as_str()
                .or_else(|| value["uuid"].as_str())
                .or_else(|| value["id"].as_str())
                .or_else(|| value["_kite_record_id"].as_str())
                .map(str::to_owned)
                .unwrap_or_else(|| crate::fingerprint(&value.to_string()))
        } else if let Some(id) = p["call_id"].as_str() {
            id.into()
        } else {
            continue;
        };
        result
            .entry(id.clone())
            .and_modify(|old| *old = std::cmp::min(*old, (offset, 0)))
            .or_insert((offset, 0));
        if p["type"] == "function_call_output" {
            result.insert(format!("{id}-answer"), (offset, 1));
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn failed_history_keeps_the_bounded_remote_cause_for_diagnostics() {
        let reference = AgentSession {
            source: "owned".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "thread".into(),
        };
        let value = response(
            &reference,
            None,
            kite_ssh::ExecOutput {
                stdout: b"kite-history-v1\nstamp\n".to_vec(),
                stderr: format!("node protocol: backend option denied{}", "x".repeat(2000))
                    .into_bytes(),
                exit_status: Some(1),
            },
        );
        assert!(!value.available);
        assert!(value.problem.contains("backend option denied"));
        assert!(value.problem.len() < 640);
        assert!(value.items.is_empty());
    }
    #[test]
    fn projected_positions_use_the_same_identity_as_codex_and_claude_items() {
        for provider in ["codex", "claude"] {
            let record = if provider == "claude" {
                serde_json::json!({"type":"assistant", "_kite_record_id":"original", "_kite_offset":42, "message":{"content":[{"type":"text", "text":"kept"}]}})
            } else {
                serde_json::json!({"type":"response_item", "_kite_record_id":"original", "_kite_offset":42, "payload":{"type":"message", "role":"assistant", "content":[{"type":"text", "text":"kept"}]}})
            };
            let bytes = record.to_string();
            let items = parse_history(provider, bytes.as_bytes());
            assert_eq!(
                record_positions(bytes.as_bytes()).get(&items[0].id),
                Some(&(42, 0))
            );
        }
    }
    #[test]
    fn claude_tool_positions_follow_their_text_within_the_original_record() {
        let row = serde_json::json!({"uuid":"assistant-row", "type":"assistant", "_kite_offset":42,
            "message":{"content":[{"type":"text", "text":"Before"}, {"type":"tool_use", "id":"call", "name":"create_image", "input":{}}]}});
        let positions = record_positions(row.to_string().as_bytes());
        assert_eq!(positions.get("assistant-row"), Some(&(42, 0)));
        assert_eq!(positions.get("call"), Some(&(42, 1)));
    }
    #[test]
    fn pending_source_is_distinct_from_failed_transport_or_invalid_output() {
        let reference = AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "thread".into(),
        };
        let output = |stdout: &[u8], exit| kite_ssh::ExecOutput {
            stdout: stdout.to_vec(),
            stderr: Vec::new(),
            exit_status: exit,
        };
        let pending = response(
            &reference,
            None,
            output(b"kite-history-pending-v1\n", Some(0)),
        );
        assert!(pending.source_pending);
        assert!(!pending.available);
        assert!(pending.problem.is_empty());
        assert_eq!(pending.key, key(&reference));
        for bad in [
            output(b"kite-history-pending-v1\n", None),
            output(b"kite-history-pending-v1\n", Some(1)),
            output(b"kite-history-pending-v1\ntruncated", Some(0)),
        ] {
            let failed = response(&reference, None, bad);
            assert!(!failed.source_pending);
            assert!(!failed.available);
            assert!(!failed.problem.is_empty());
        }
    }
    #[test]
    fn control_history_is_separate_from_the_bounded_display_and_frames_are_checked() {
        let data = b"kite-codex-history-v2\n8\ncontrol\nrecent-chat";
        let (control, display) = codex_projection(data).unwrap();
        assert_eq!(control, b"control\n");
        assert_eq!(display, b"recent-chat");
        for invalid in [
            b"old unframed history".as_slice(),
            b"kite-codex-history-v2\n99\nx",
            b"kite-codex-history-v2\n2000000\nx",
            b"kite-codex-history-v2\nno\nx",
        ] {
            assert!(codex_projection(invalid).is_none());
        }
    }

    #[test]
    fn page_metadata_is_separate_from_messages_and_required_fields_are_checked() {
        let data = br#"{"type":"kite_history_page","start":"1:2:0:12","end":"1:2:12:12","has_older":false,"has_newer":false}
records
"#;
        let (page, records) = display_page(data).unwrap();
        assert_eq!(page.end, "1:2:12:12");
        assert_eq!(records, b"records\n");
        assert!(display_page(b"{}\n").is_none());
        assert!(display_page(b"not json\n").is_none());
    }

    #[test]
    fn a_tool_call_and_its_output_can_span_pages_without_losing_details() {
        let call = parse_history("codex", br#"{"type":"response_item","payload":{"type":"function_call","call_id":"call","name":"Bash","arguments":"echo hello"}}
"#);
        let output = parse_history("codex", br#"{"type":"response_item","payload":{"type":"function_call_output","call_id":"call","output":"hello"}}
"#);
        let items = merge(&call, &output);
        assert_eq!(items.len(), 1);
        let tool = items[0].tool().unwrap();
        assert_eq!(tool.name, "Bash");
        assert_eq!(tool.arguments, "echo hello");
        assert_eq!(tool.output, "hello");
        assert!(tool.complete);
    }

    #[test]
    fn async_message_receipts_merge_across_pages_and_reconnect_as_one_assistant_message() {
        let call = parse_history("codex", br#"{"type":"response_item","_kite_offset":100,"payload":{"type":"function_call","call_id":"async-message","name":"send_message_to_user_async","arguments":"{\"message\":\"Shared config is ready.\"}"}}
"#);
        let output = parse_history("codex", br#"{"type":"response_item","_kite_offset":200,"payload":{"type":"function_call_output","call_id":"async-message","output":"{\"accepted\":true}"}}
"#);
        for messages in [merge(&call, &output), merge(&output, &call)] {
            let messages = merge(&messages, &merge(&call, &output));
            assert_eq!(messages.len(), 1);
            assert!(messages[0].tool().as_ref().unwrap().complete);
            let displayed = messages[0].presentation();
            assert_eq!(displayed.id, "async-message");
            assert_eq!(displayed.role, crate::Role::Assistant);
            assert_eq!(displayed.text(), "Shared config is ready.");
            assert!(displayed.tool().is_none());
        }
    }
}

#[cfg(test)]
mod transport_tests {
    use super::*;
    use std::io::Write;
    #[test]
    fn terminal_error_identity_and_source_position_survive_history_backfill() {
        let record = serde_json::json!({"type":"event_msg","_kite_offset":4321,"payload":{"type":"task_complete","turn_id":"failed","error":{"message":"model unavailable","codex_error_info":"server_overloaded"}}});
        let projected = serde_json::to_vec(&record).unwrap();
        let messages = parse_history("codex", &projected);
        let positions = record_positions(&projected);
        assert_eq!(positions[&messages[0].id], (4321, 0));
        let mut original = record;
        original.as_object_mut().unwrap().remove("_kite_offset");
        let original = parse_history("codex", &serde_json::to_vec(&original).unwrap());
        assert_eq!(messages, original);
        assert_eq!(merge(&messages, &original), messages);
    }
    #[test]
    fn compressed_pages_decode_with_a_hard_bound() {
        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        encoder.write_all(b"projected records").unwrap();
        assert_eq!(
            decode_history(&encoder.finish().unwrap()).unwrap(),
            b"projected records"
        );
        let mut bomb = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        bomb.write_all(&vec![b'x'; 5 * 1024 * 1024]).unwrap();
        assert!(decode_history(&bomb.finish().unwrap()).is_none());
        assert!(decode_history(b"not gzip").is_none());
    }
    #[test]
    fn transport_offsets_do_not_change_provider_message_identity() {
        let original=br#"{"timestamp":"2026-10-31T00:00:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"same message"}]}}"#;
        let mut projected: serde_json::Value = serde_json::from_slice(original).unwrap();
        projected["_kite_offset"] = 12345.into();
        let projected = serde_json::to_vec(&projected).unwrap();
        assert_eq!(
            parse_history("codex", original),
            parse_history("codex", &projected)
        );
        assert_eq!(
            record_positions(&projected).values().next(),
            Some(&(12345, 0))
        );
    }

    #[test]
    fn cached_native_threads_keep_their_history_keys() {
        for (agent, expected_key) in [
            ("codex", "herdr:codex:codex:id:thread-42"),
            ("claude", "herdr:claude:claude:id:thread-42"),
        ] {
            let read = |source: &str, kind: &str| -> AgentSession {
                serde_json::from_value(serde_json::json!({
                    "source": source, "agent": agent, "kind": kind, "value": "thread-42"
                }))
                .unwrap()
            };
            let canonical = read(&format!("kite:{agent}"), "id");
            for source in [format!("herdr:{agent}"), format!("hc:{agent}")] {
                assert_eq!(read(&source, "id"), canonical);
                assert_eq!(read(&source, "path").source, source);
            }
            assert_eq!(key(&canonical), crate::fingerprint(expected_key));
            assert_eq!(read("kite:harness", "id").source, "kite:harness");
        }
    }

    #[test]
    fn pi_harness_projected_history_decodes_messages_and_controls() {
        let reference = AgentSession {
            source: "kite:harness".into(),
            agent: "pi".into(),
            kind: "id".into(),
            value: "12345678-1234-1234-1234-123456789abc".into(),
        };
        let controls = br#"{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","failed":false}}
"#;
        let display = br#"{"type":"kite_history_page","start":"1:1:0:1","end":"1:1:1:1","has_older":false,"has_newer":false}
{"type":"response_item","payload":{"id":"pi-msg-1","type":"message","role":"assistant","content":[{"type":"text","text":"Hello from Pi"}]}}
"#;
        let mut framed = format!("kite-codex-history-v2\n{}\n", controls.len()).into_bytes();
        framed.extend_from_slice(controls);
        framed.extend_from_slice(display);
        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        encoder.write_all(&framed).unwrap();
        let mut stdout = b"kite-history-v1\npi-stamp-1\n".to_vec();
        stdout.extend_from_slice(&encoder.finish().unwrap());

        let parsed = response(
            &reference,
            None,
            kite_ssh::ExecOutput {
                stdout,
                stderr: Vec::new(),
                exit_status: Some(0),
            },
        );
        assert!(parsed.available);
        assert!(parsed.problem.is_empty());
        assert_eq!(parsed.stamp, "pi-stamp-1");
        assert_eq!(parsed.items.len(), 1);
        assert_eq!(parsed.items[0].id, "pi-msg-1");
        assert_eq!(parsed.items[0].role, crate::Role::Assistant);
        assert_eq!(parsed.items[0].text(), "Hello from Pi");
        assert!(parsed.page.is_some());
    }
}
