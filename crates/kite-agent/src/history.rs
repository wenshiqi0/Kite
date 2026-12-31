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
    #[serde(default)]
    stream_revision: Option<u64>,
    #[serde(default)]
    stream_final: Option<bool>,
    #[serde(default)]
    stream_raw_bytes: Option<usize>,
    #[serde(default)]
    stream_raw_sha256: Option<String>,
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
            let mut payload = serde_json::json!({
                "type": "message",
                "role": "assistant",
                "id": row.id,
                "phase": if row.intermediate { "commentary" } else { "final_answer" },
                "_kite_content_fingerprint": row.source_fingerprint,
                "content": [{"type": "text", "text": message.text}],
            });
            if let Some(rev) = row.stream_revision {
                payload["_kite_stream_revision"] = serde_json::json!(rev);
            }
            if let Some(fin) = row.stream_final {
                payload["_kite_stream_final"] = serde_json::json!(fin);
            }
            if let Some(raw_bytes) = row.stream_raw_bytes {
                payload["_kite_stream_raw_bytes"] = serde_json::json!(raw_bytes);
            }
            if let Some(raw_sha256) = &row.stream_raw_sha256 {
                payload["_kite_stream_raw_sha256"] = serde_json::json!(raw_sha256);
            }
            let record = serde_json::json!({
                "type": "response_item",
                "_kite_offset": row.offset,
                "payload": payload,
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
    read_with_cwd(ssh, reference, previous, None).await
}

pub async fn read_with_cwd(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    cwd: Option<&str>,
) -> Arc<History> {
    request(
        ssh,
        reference,
        previous,
        None,
        Window::Standalone,
        false,
        cwd,
    )
    .await
}

/// Foreground viewport only. Other history consumers need a standalone page.
pub async fn follow(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
) -> Arc<History> {
    follow_with_cwd(ssh, reference, previous, None).await
}

pub async fn follow_with_cwd(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    cwd: Option<&str>,
) -> Arc<History> {
    request(ssh, reference, previous, None, Window::Follow, true, cwd).await
}

/// Resume across a disconnect using the cached anchor when available, or fetch a recent page.
pub async fn resume(
    ssh: &Session,
    reference: &AgentSession,
    previous: Arc<History>,
) -> Arc<History> {
    resume_with_cwd(ssh, reference, previous, None).await
}

pub async fn resume_with_cwd(
    ssh: &Session,
    reference: &AgentSession,
    previous: Arc<History>,
    cwd: Option<&str>,
) -> Arc<History> {
    let window = if previous.receipt_cursor().is_some() {
        Window::Follow
    } else {
        Window::Recent
    };
    request(ssh, reference, Some(previous), None, window, true, cwd).await
}

pub async fn older_page(
    ssh: &Session,
    reference: &AgentSession,
    cursor: &str,
    newer: bool,
) -> Arc<History> {
    older_page_with_cwd(ssh, reference, cursor, newer, None).await
}

pub async fn older_page_with_cwd(
    ssh: &Session,
    reference: &AgentSession,
    cursor: &str,
    newer: bool,
    cwd: Option<&str>,
) -> Arc<History> {
    if !crate::providers::registered(&reference.agent)
        || cursor.len() > 128
        || !cursor.bytes().all(|c| c.is_ascii_digit() || c == b':')
    {
        return Arc::new(History::default());
    }
    request(
        ssh,
        reference,
        None,
        Some((cursor, newer)),
        Window::Recent,
        true,
        cwd,
    )
    .await
}

enum Window {
    Standalone,
    Recent,
    Follow,
}

fn history_command(
    reference: &AgentSession,
    previous: Option<&History>,
    page: Option<(&str, bool)>,
    window: Window,
    compact: bool,
    cwd: Option<&str>,
) -> Result<String, Option<&'static str>> {
    if !crate::providers::registered(&reference.agent) {
        return Err(None);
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
            return Err(Some("invalid harness history reference"));
        }
    } else {
        if !matches!(reference.kind.as_str(), "id" | "path") {
            return Err(None);
        }
        let value = &reference.value;
        if value.is_empty() || value.len() > 1024 || value.contains(['\0', '\n', '\r']) {
            return Err(None);
        }
        if reference.kind == "id"
            && !value
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        {
            return Err(None);
        }
    }

    let target = if reference.kind == "id" {
        format!("--thread {}", crate::composer::quote(&reference.value))
    } else {
        format!("--file {}", crate::composer::quote(&reference.value))
    };
    let mut command = format!(
        "history --provider {} {}",
        crate::composer::quote(&reference.agent),
        target,
    );
    if reference.kind == "id"
        && let Some(cwd) = cwd.filter(|s| !s.is_empty())
    {
        if !cwd.starts_with('/') || cwd.len() > 4096 || cwd.chars().any(char::is_control) {
            return Err(Some("invalid history cwd"));
        }
        command.push_str(&format!(" --cwd {}", crate::composer::quote(cwd)));
    }
    let cursor = match window {
        Window::Standalone => None,
        Window::Recent => Some("latest"),
        Window::Follow => Some(
            previous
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
    if let Some(cursor) = cursor {
        command.push_str(&format!(
            " --history-window {}",
            crate::composer::quote(cursor)
        ));
    }
    if compact {
        command.push_str(" --lazy-tool-details");
    }
    if cursor.is_some_and(|end| end != "latest")
        && let Some(anchor) = previous
            .and_then(|h| h.page.as_ref())
            .and_then(|p| p.anchor.as_deref())
            .filter(|s| is_digest(s))
    {
        command.push_str(&format!(
            " --history-anchor {}",
            crate::composer::quote(anchor)
        ));
    }
    if compact && page.is_none() {
        let stamp = previous
            .and_then(|history| history.page.as_ref())
            .and_then(|page| page.controls_stamp.as_deref())
            .unwrap_or_default();
        command.push_str(&format!(
            " --known-controls {}",
            crate::composer::quote(stamp)
        ));
    }
    if let Some(old) = previous {
        command.push_str(&format!(" --name {}", crate::composer::quote(&old.stamp)));
    }
    if let Some((cursor, newer)) = page {
        command.push_str(&format!(
            " --{} {}",
            if newer { "after" } else { "before" },
            crate::composer::quote(cursor)
        ));
    }
    Ok(command)
}

async fn request(
    ssh: &Session,
    reference: &AgentSession,
    previous: Option<Arc<History>>,
    page: Option<(&str, bool)>,
    window: Window,
    compact: bool,
    cwd: Option<&str>,
) -> Arc<History> {
    let cache_key = key(reference);
    let previous = previous.filter(|p| p.key == cache_key);
    let command = match history_command(reference, previous.as_deref(), page, window, compact, cwd)
    {
        Ok(command) => command,
        Err(Some(problem)) => return unavailable(&cache_key, problem.into()),
        Err(None) => return Arc::new(History::default()),
    };
    let output = match tokio::time::timeout(
        Duration::from_secs(30),
        ssh.exec(&crate::composer::helper_command(&command), &[]),
    )
    .await
    {
        Ok(Ok(output)) => output,
        Ok(Err(error)) => return unavailable(&cache_key, format!("history transport: {error}")),
        Err(_) => return unavailable(&cache_key, "history request timed out".into()),
    };
    response(reference, previous, output)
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
    let Some(decoded) = decode_history(bytes) else {
        return unavailable(&cache_key, "invalid compressed history response".into());
    };
    let Some(parts) = codex_projection(&decoded) else {
        return unavailable(&cache_key, "invalid provider history projection".into());
    };
    let Some((page, display)) = display_page(parts.1) else {
        return unavailable(&cache_key, "invalid history page".into());
    };
    let page = Some(page);
    let Some(async_input) = decode_controls(reference, previous.as_deref(), page.as_ref(), parts.0)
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
        items: parse_history(&reference.agent, display),
        async_input,
        positions: record_positions(display),
        page,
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

/// Merge chronological pages, retaining tool details split across a page boundary
/// and keeping the dominant versioned assistant message `(stream_final, stream_revision)`.
pub fn merge_item(older: &Item, newer: &Item) -> Item {
    let older_wins_version = older.role == crate::Role::Assistant
        && newer.role == crate::Role::Assistant
        && (older.stream_revision.is_some()
            || newer.stream_revision.is_some()
            || older.stream_final.is_some()
            || newer.stream_final.is_some())
        && match (older.is_stream_final(), newer.is_stream_final()) {
            (true, false) => true,
            (false, true) => false,
            _ => match (older.stream_revision, newer.stream_revision) {
                (Some(o), Some(n)) => o > n,
                (Some(_), None) => true,
                _ => false,
            },
        };
    let mut next = if older_wins_version {
        older.clone()
    } else {
        newer.clone()
    };
    let other = if older_wins_version { newer } else { older };
    next.inherit_skill_labels(other);
    if next.question_replies().next().is_none() {
        next.blocks
            .extend(other.question_replies().cloned().map(Block::QuestionReply));
    }
    if let (Some(old), Some(new)) = (older.tool(), next.tool_mut()) {
        if new.name.is_empty() || new.name == "tool" {
            new.name = old.name.clone();
        }
        if (new.arguments.is_empty() || new.arguments == "{}") && new.arguments_file.is_none() {
            if !old.arguments.is_empty() {
                new.arguments = old.arguments.clone();
            }
            new.arguments_file = old.arguments_file.clone();
        }
        if new.title.is_none() {
            new.title = old.title.clone();
        }
        if new.kind.is_none() {
            new.kind = old.kind.clone();
        }
        if new.locations.is_empty() {
            new.locations = old.locations.clone();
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
    let mut fallback_counts: std::collections::HashMap<String, usize> =
        std::collections::HashMap::new();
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
            let mut claude_line = value.clone();
            if let Some(obj) = claude_line.as_object_mut() {
                obj.insert("_kite_offset".into(), Value::from(offset));
            }
            for (rank, item) in parse_history("claude", claude_line.to_string().as_bytes())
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
                .unwrap_or_else(|| {
                    let raw_key = value.to_string();
                    let count = fallback_counts.entry(raw_key).or_insert(0);
                    let occ = *count;
                    *count += 1;
                    crate::fallback_record_id(&value, occ, Some(offset))
                })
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

    #[test]
    fn unified_history_command_aligns_codex_claude_and_managed_harnesses() {
        let thread = "12345678-1234-1234-1234-123456789abc";
        let anchor = "a".repeat(64);
        let controls = "b".repeat(64);
        let prev = History {
            key: String::new(),
            stamp: "1:2:3:4:media-v3".into(),
            available: true,
            page: Some(Page {
                start: "1:2:0:3".into(),
                end: "1:2:3:3".into(),
                anchor: Some(anchor.clone()),
                controls_stamp: Some(controls.clone()),
                ..Page::default()
            }),
            ..History::default()
        };

        for (source, agent) in [
            ("kite:codex", "codex"),
            ("kite:claude", "claude"),
            ("kite:harness", "antigravity"),
            ("kite:harness", "pi"),
            ("kite:harness", "dsh"),
            ("kite:harness", "ply"),
        ] {
            let reference = AgentSession {
                source: source.into(),
                agent: agent.into(),
                kind: "id".into(),
                value: thread.into(),
            };
            let cmd =
                history_command(&reference, Some(&prev), None, Window::Follow, true, None).unwrap();
            assert!(cmd.starts_with(&format!("history --provider '{agent}' --thread '{thread}'")));
            assert!(cmd.contains("--history-window '1:2:3:3'"));
            assert!(cmd.contains("--lazy-tool-details"));
            assert!(cmd.contains(&format!("--history-anchor '{anchor}'")));
            assert!(cmd.contains(&format!("--known-controls '{controls}'")));
            assert!(cmd.contains("--name '1:2:3:4:media-v3'"));
        }

        // B-7: Verified session cwd is forwarded as `--cwd` for Claude ID history reads.
        let claude_id = AgentSession {
            source: "kite:claude".into(),
            agent: "claude".into(),
            kind: "id".into(),
            value: thread.into(),
        };
        let claude_cmd = history_command(
            &claude_id,
            None,
            None,
            Window::Follow,
            true,
            Some("/home/user/workspace/project"),
        )
        .unwrap();
        assert!(claude_cmd.contains("--cwd '/home/user/workspace/project'"));

        // Trailing spaces in legitimate absolute paths are preserved verbatim (never trimmed).
        let trailing_cmd = history_command(
            &claude_id,
            None,
            None,
            Window::Follow,
            true,
            Some("/home/user/workspace/project "),
        )
        .unwrap();
        assert!(trailing_cmd.contains("--cwd '/home/user/workspace/project '"));

        // Empty cwd is treated as unprovided; non-empty invalid cwds fail closed rather than
        // dropping --cwd and widening Claude lookups across unrelated projects.
        let empty_cmd =
            history_command(&claude_id, None, None, Window::Follow, true, Some("")).unwrap();
        assert!(!empty_cmd.contains("--cwd "));

        let oversized_cwd = format!("/{}", "a".repeat(4096));
        for invalid_cwd in [
            "   ",
            "relative/path",
            " /home/user/workspace",
            "/home/user\tworkspace",
            "/home/user\nworkspace",
            "/home/user\rworkspace",
            "/home/user\0workspace",
            oversized_cwd.as_str(),
        ] {
            assert_eq!(
                history_command(
                    &claude_id,
                    None,
                    None,
                    Window::Follow,
                    true,
                    Some(invalid_cwd),
                ),
                Err(Some("invalid history cwd")),
                "expected fail-closed rejection for {invalid_cwd:?}"
            );
        }

        let claude_path = AgentSession {
            source: "kite:claude".into(),
            agent: "claude".into(),
            kind: "path".into(),
            value: "/home/user/.claude/projects/demo/session.jsonl".into(),
        };
        let path_cmd = history_command(
            &claude_path,
            None,
            Some(("1:2:0:3", false)),
            Window::Recent,
            true,
            Some("/home/user/workspace/project"),
        )
        .unwrap();
        assert!(path_cmd.starts_with(
            "history --provider 'claude' --file '/home/user/.claude/projects/demo/session.jsonl'"
        ));
        assert!(!path_cmd.contains("--cwd "));
        assert!(path_cmd.contains("--history-window 'latest'"));
        assert!(path_cmd.contains("--before '1:2:0:3'"));

        // Invalid harness reference is explicitly rejected.
        let bad_harness = AgentSession {
            source: "kite:harness".into(),
            agent: "antigravity".into(),
            kind: "path".into(),
            value: "/tmp/history.jsonl".into(),
        };
        assert_eq!(
            history_command(&bad_harness, None, None, Window::Follow, true, None),
            Err(Some("invalid harness history reference"))
        );

        // Unknown provider is ignored.
        let unknown = AgentSession {
            source: "kite:unknown".into(),
            agent: "unknown".into(),
            kind: "id".into(),
            value: thread.into(),
        };
        assert_eq!(
            history_command(&unknown, None, None, Window::Follow, true, None),
            Err(None)
        );
    }
}
