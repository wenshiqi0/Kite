//! Standardized 5k/20k long-transcript performance benchmarks and correctness
//! regressions for `kite-agent` history parsing and `kite-app` `AppCore`
//! incremental pagination + streaming delta publication.

use flate2::{Compression, write::GzEncoder};
use kite_agent::{Block, Item, Role, history, parse_history};
use kite_app::{
    AppCore, AuthRegistry, LegacyImport, Observer, SavedHost, SecretStorage, Snapshot,
    keys::generate_ed25519,
};
use russh::keys::PrivateKey;
use russh::server::{self, Auth, Handle, Msg, Session as ServerSession};
use russh::{Channel, ChannelId};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::Notify;

const BENCH_SEED: u64 = 0x4B49_5445_2026_0001;
const SESSION_ID: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const THREAD_ID: &str = "00000000-0000-0000-0000-000000002026";
const PANE_ID: &str = "kite-harness-antigravity-bench";
const MAX_HISTORY_PAYLOAD_BYTES: usize = 4 * 1024 * 1024;

/// Deterministic SplitMix64 PRNG (zero external RNG dependencies).
#[derive(Clone, Debug)]
struct SplitMix64 {
    state: u64,
}

impl SplitMix64 {
    fn new(seed: u64) -> Self {
        Self { state: seed }
    }

    fn next_u64(&mut self) -> u64 {
        self.state = self.state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn next_usize(&mut self, upper: usize) -> usize {
        if upper <= 1 {
            return 0;
        }
        (self.next_u64() % upper as u64) as usize
    }
}

#[derive(Clone, Debug)]
struct SyntheticRecord {
    id: String,
    role: Role,
    jsonl_lines: Vec<String>,
}

struct SyntheticTranscript {
    records: Vec<SyntheticRecord>,
    total_lines: usize,
}

impl SyntheticTranscript {
    fn generate(item_count: usize, seed: u64) -> Self {
        let mut rng = SplitMix64::new(seed);
        let mut records = Vec::with_capacity(item_count);
        let mut offset: u64 = 0;

        let user_prompts = [
            "请排查长对话切换和向上翻页时的滚动锚点漂移，顺便核对 20k 条记录下的内存占用。",
            "Compare the incremental journal delta size against full replay when streaming 400 chars/s.",
            "帮我把构建产物里的 Markdown 表格渲染和代码块缩进一起回归一遍，确保中英文混排不抖动。",
            "Verify that prepending older history pages keeps the visible message anchored without jumps.",
            "检查最近一轮 CI 日志里的 clippy 告警和 SwiftUI 布局耗时统计，列出 P95 最高的三个热点。",
        ];
        let tool_names = [
            "exec_command",
            "read_file",
            "search_code",
            "MCP Tool desktop_screenshot",
        ];
        let topics = [
            "视口虚拟化",
            "增量解析缓存",
            "行高索引树",
            "历史分页合并",
            "流式尾行对齐",
        ];

        let mut index = 0usize;
        while index < item_count {
            let phase = index % 9;
            if phase == 0 {
                let id = format!("bench-item-{index:05}");
                let prompt = user_prompts[rng.next_usize(user_prompts.len())];
                let text = format!("[Turn {:05}] {prompt}", index / 9);
                let line = json!({
                    "_kite_offset": offset,
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "id": id,
                        "role": "user",
                        "content": [{"type": "input_text", "text": text}]
                    }
                })
                .to_string();
                offset += 1;
                records.push(SyntheticRecord {
                    id,
                    role: Role::User,
                    jsonl_lines: vec![line],
                });
                index += 1;
            } else if matches!(phase, 1..=3) {
                // Consecutive tool-call burst (3 calls back-to-back) to exercise grouping and call/output correlation.
                let id = format!("bench-item-{index:05}");
                let tool_name = tool_names[rng.next_usize(tool_names.len())];
                let failed = rng.next_usize(37) == 0;
                let arguments = if tool_name.starts_with("MCP Tool ") {
                    json!({
                        "toolSummary": format!("Capture frame #{index}"),
                        "params": {"display": 10, "step": index}
                    })
                    .to_string()
                } else {
                    json!({
                        "cmd": format!("cargo test --bench step_{index} -- --nocapture"),
                        "cwd": "/workspace/Kite"
                    })
                    .to_string()
                };
                let output = if failed {
                    format!("exit status 1: transient check mismatch at item {index}")
                } else {
                    format!("ok ({} ms): verified batch {index}", 4 + rng.next_usize(40))
                };
                let call_line = json!({
                    "_kite_offset": offset,
                    "type": "response_item",
                    "payload": {
                        "type": "function_call",
                        "call_id": id,
                        "name": tool_name,
                        "arguments": arguments
                    }
                })
                .to_string();
                offset += 1;
                let output_line = json!({
                    "_kite_offset": offset,
                    "type": "response_item",
                    "payload": {
                        "type": "function_call_output",
                        "call_id": id,
                        "output": output,
                        "failed": failed
                    }
                })
                .to_string();
                offset += 1;
                records.push(SyntheticRecord {
                    id,
                    role: Role::Tool,
                    jsonl_lines: vec![call_line, output_line],
                });
                index += 1;
            } else if phase == 8 && rng.next_usize(16) == 0 {
                let turn_id = format!("bench-err-{index:05}");
                let id = format!("turn-error-{turn_id}");
                let line = json!({
                    "_kite_offset": offset,
                    "type": "event_msg",
                    "payload": {
                        "type": "task_complete",
                        "turn_id": turn_id,
                        "last_agent_message": null,
                        "error": {
                            "code": "server_overloaded",
                            "message": format!("Synthetic transient overload at turn {index}; retry preserves prior rows.")
                        }
                    }
                })
                .to_string();
                offset += 1;
                records.push(SyntheticRecord {
                    id,
                    role: Role::Error,
                    jsonl_lines: vec![line],
                });
                index += 1;
            } else {
                let id = format!("bench-item-{index:05}");
                let topic = topics[rng.next_usize(topics.len())];
                let latency_ms = 2 + rng.next_usize(18);
                let cached = 60 + rng.next_usize(40);
                let rich = phase == 4 || phase == 7;
                let markdown = if rich {
                    format!(
                        "## {topic}分析 #{index}\n\n\
                         已完成**基线采样。**以下汇总覆盖 `kite-app` 增量切片与长列表渲染：\n\n\
                         - [x] 验证第 {index} 条记录顺序与身份稳定\n\
                         - [ ] 对比 P95 帧间隔（当前 `{latency_ms}ms`，命中率 `{cached}%`）\n\n\
                         ```rust\n\
                         let revision = {index}u64;\n\
                         let delta = core.conversation_since(ctx, revision);\n\
                         assert!(!delta.reset);\n\
                         ```\n\n\
                         | 指标 | 数值 | 状态 |\n\
                         | :--- | ---: | :--- |\n\
                         | 延迟 | {latency_ms}ms | 通过 |\n\
                         | 缓存 | {cached}% | 稳定 |"
                    )
                } else {
                    format!(
                        "第 {index} 条补充说明：**{topic}** 在连续更新下仅重算受影响尾部切片，\
                         实测耗时 `{latency_ms}ms`，未触发全量回放。"
                    )
                };
                let line = json!({
                    "_kite_offset": offset,
                    "type": "response_item",
                    "payload": {
                        "type": "message",
                        "id": id,
                        "role": "assistant",
                        "phase": if phase == 5 { "commentary" } else { "final_answer" },
                        "content": [{"type": "output_text", "text": markdown}]
                    }
                })
                .to_string();
                offset += 1;
                records.push(SyntheticRecord {
                    id,
                    role: Role::Assistant,
                    jsonl_lines: vec![line],
                });
                index += 1;
            }
        }

        Self {
            records,
            total_lines: offset as usize,
        }
    }

    fn jsonl_bytes(&self, start: usize, end: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity((end.saturating_sub(start)) * 320);
        for rec in &self.records[start..end] {
            for line in &rec.jsonl_lines {
                out.extend_from_slice(line.as_bytes());
                out.push(b'\n');
            }
        }
        out
    }

    /// Encode a page `[start..end)` into the exact `kite-history-v1` gzipped wire format
    /// returned by `kite-node backend harness-history`.
    fn encode_history_page(&self, start: usize, end: usize, stamp: &str) -> Vec<u8> {
        let total = self.records.len();
        let header = json!({
            "type": "kite_history_page",
            "start": format!("1:1:{start}:{total}"),
            "end": format!("1:1:{end}:{total}"),
            "has_older": start > 0,
            "has_newer": end < total,
            "reset": false
        })
        .to_string();

        let body = self.jsonl_bytes(start, end);
        let mut framed = Vec::with_capacity(64 + header.len() + body.len());
        framed.extend_from_slice(b"kite-codex-history-v2\n0\n");
        framed.extend_from_slice(header.as_bytes());
        framed.push(b'\n');
        framed.extend_from_slice(&body);
        assert!(
            framed.len() <= MAX_HISTORY_PAYLOAD_BYTES,
            "synthetic page [{start}..{end}) exceeded 4 MiB protocol limit ({} bytes)",
            framed.len()
        );

        let mut gzip = GzEncoder::new(Vec::new(), Compression::fast());
        gzip.write_all(&framed).unwrap();
        let compressed = gzip.finish().unwrap();

        let mut response = format!("kite-history-v1\n{stamp}\n").into_bytes();
        response.extend_from_slice(&compressed);
        response
    }
}

fn percentile_ms(samples: &[f64], fraction: f64) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sorted = samples.to_vec();
    sorted.sort_by(f64::total_cmp);
    let idx = ((fraction * sorted.len() as f64).ceil() as usize)
        .saturating_sub(1)
        .min(sorted.len() - 1);
    sorted[idx]
}

fn elapsed_ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1_000.0
}

#[test]
fn synthetic_transcript_generator_is_deterministic_and_mixed() {
    let first = SyntheticTranscript::generate(5_000, BENCH_SEED);
    let second = SyntheticTranscript::generate(5_000, BENCH_SEED);
    assert_eq!(first.records.len(), 5_000);
    assert_eq!(first.total_lines, second.total_lines);
    assert_eq!(
        first.jsonl_bytes(0, 5_000),
        second.jsonl_bytes(0, 5_000),
        "fixed-seed generator must be byte-for-byte deterministic"
    );

    let mut users = 0usize;
    let mut assistants = 0usize;
    let mut tools = 0usize;
    let mut errors = 0usize;
    for rec in &first.records {
        match rec.role {
            Role::User => users += 1,
            Role::Assistant => assistants += 1,
            Role::Tool => tools += 1,
            Role::Error => errors += 1,
        }
    }
    assert!(users > 500, "expected realistic user count, got {users}");
    assert!(
        assistants > 2_000,
        "expected realistic assistant count, got {assistants}"
    );
    assert!(tools > 1_500, "expected realistic tool count, got {tools}");
    assert!(errors > 10, "expected periodic error items, got {errors}");
}

#[test]
fn parse_and_merge_5k_and_20k_synthetic_history() {
    for &count in &[5_000usize, 20_000usize] {
        let gen_start = Instant::now();
        let transcript = SyntheticTranscript::generate(count, BENCH_SEED);
        let raw = transcript.jsonl_bytes(0, count);
        let gen_ms = elapsed_ms(gen_start);

        // 1. Paged parsing (2,000 items/page, matching production paginated history reads).
        let page_size = 2_000usize;
        let paged_start = Instant::now();
        let mut page_times = Vec::new();
        let mut pages: Vec<Vec<Item>> = Vec::new();
        for start in (0..count).step_by(page_size) {
            let end = (start + page_size).min(count);
            let slice = transcript.jsonl_bytes(start, end);
            let t0 = Instant::now();
            let parsed_page = parse_history("antigravity", &slice);
            page_times.push(elapsed_ms(t0));
            assert_eq!(parsed_page.len(), end - start);
            pages.push(parsed_page);
        }
        let paged_total_ms = elapsed_ms(paged_start);

        // 2. Overlapping cross-page merge check via `kite_agent::history::merge`.
        let merge_start = Instant::now();
        let mut merged = Vec::with_capacity(count);
        for page in &pages {
            if merged.is_empty() {
                merged = page.clone();
            } else {
                // Include a 16-item overlap to exercise deduplication & merge_item.
                let tail_overlap = merged.len().saturating_sub(16);
                let mut incoming = merged[tail_overlap..].to_vec();
                incoming.extend_from_slice(page);
                merged = history::merge(&merged, &incoming);
            }
        }
        let merge_ms = elapsed_ms(merge_start);
        assert_eq!(merged.len(), count);
        for (idx, item) in merged.iter().enumerate() {
            assert_eq!(item.id, transcript.records[idx].id);
            assert_eq!(item.role, transcript.records[idx].role);
            if item.role == Role::Tool {
                let tool = item.tool().expect("tool item must contain a Tool block");
                assert!(tool.complete, "tool {} must correlate its output", item.id);
            }
        }

        // 3. Presentation projection pass across all parsed items.
        let pres_start = Instant::now();
        let mut cjk_markdown_rows = 0usize;
        for item in &merged {
            let presented = item.presentation();
            if presented.role == Role::Assistant
                && presented
                    .blocks
                    .iter()
                    .any(|b| matches!(b, Block::Text(t) if t.contains("| 指标 |")))
            {
                cjk_markdown_rows += 1;
            }
        }
        let pres_ms = elapsed_ms(pres_start);
        assert!(
            cjk_markdown_rows > 0,
            "expected rich CJK + Markdown table assistant items"
        );

        // 4. Single-shot parse of 5k items (and 20k items) to track parser scaling.
        let single_start = Instant::now();
        let single = parse_history("antigravity", &raw);
        let single_ms = elapsed_ms(single_start);
        assert_eq!(single.len(), count);
        assert_eq!(single[0].id, transcript.records[0].id);
        assert_eq!(single[count - 1].id, transcript.records[count - 1].id);

        eprintln!(
            "[KITE-RUST-BENCH] scenario=parse_and_merge items={count} bytes={} gen_ms={gen_ms:.2} paged_total_ms={paged_total_ms:.2} page_p50_ms={:.2} page_p95_ms={:.2} merge_ms={merge_ms:.2} presentation_ms={pres_ms:.2} single_shot_ms={single_ms:.2}",
            raw.len(),
            percentile_ms(&page_times, 0.50),
            percentile_ms(&page_times, 0.95),
        );

        // Generous anti-regression ceilings so CI never flakes while catching catastrophic O(N^2) stalls.
        assert!(
            paged_total_ms < 20_000.0,
            "paged parsing of {count} items regressed severely: {paged_total_ms:.1}ms"
        );
        assert!(
            merge_ms < 20_000.0,
            "merging {count} items regressed severely: {merge_ms:.1}ms"
        );
        assert!(
            single_ms < 60_000.0,
            "single-shot parsing of {count} items regressed severely: {single_ms:.1}ms"
        );
    }
}

struct MemorySecrets {
    key: String,
}

impl SecretStorage for MemorySecrets {
    fn read(&self, _: &str) -> Result<Option<Vec<u8>>, String> {
        Ok(Some(self.key.as_bytes().to_vec()))
    }

    fn write(&self, _: &str, _: &[u8]) -> Result<(), String> {
        Ok(())
    }
}

struct NotifyObserver {
    changed: Arc<Notify>,
    notifications: Arc<AtomicU64>,
}

impl Observer for NotifyObserver {
    fn changed(&self, _: Snapshot) {
        self.notifications.fetch_add(1, Ordering::Relaxed);
        self.changed.notify_waiters();
    }
}

struct BenchPeer {
    transcript: Arc<SyntheticTranscript>,
    page_size: usize,
    catalog: Arc<Mutex<Value>>,
    proxy_channel: Arc<Mutex<Option<(ChannelId, Handle)>>>,
    proxy_ready: Arc<Notify>,
    channels: BTreeMap<ChannelId, (String, Vec<u8>)>,
    served_pages: Arc<AtomicU64>,
    disconnected: Arc<AtomicBool>,
}

fn send_json(
    session: &mut ServerSession,
    channel: ChannelId,
    value: Value,
) -> Result<(), russh::Error> {
    session.data(channel, format!("{value}\n").into_bytes())
}

fn close_exec(
    session: &mut ServerSession,
    channel: ChannelId,
    status: u32,
) -> Result<(), russh::Error> {
    session.exit_status_request(channel, status)?;
    session.eof(channel)?;
    session.close(channel)
}

fn finish_json(
    session: &mut ServerSession,
    channel: ChannelId,
    value: Value,
) -> Result<(), russh::Error> {
    send_json(session, channel, value)?;
    close_exec(session, channel, 0)
}

fn finish_bytes(
    session: &mut ServerSession,
    channel: ChannelId,
    bytes: Vec<u8>,
) -> Result<(), russh::Error> {
    session.data(channel, bytes)?;
    close_exec(session, channel, 0)
}

fn gzip_json(value: &Value) -> Vec<u8> {
    use std::io::Write;
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(format!("{value}\n").as_bytes()).unwrap();
    encoder.finish().unwrap()
}

fn encode_catalog_read(command: &str, catalog: &Value) -> Vec<u8> {
    use std::hash::{Hash, Hasher};
    let mut stable = catalog.clone();
    if let Some(obj) = stable.as_object_mut() {
        obj.remove("now_ms");
    }
    let raw = serde_json::to_vec(&stable).unwrap();
    let mut h1 = std::collections::hash_map::DefaultHasher::new();
    raw.hash(&mut h1);
    let a = h1.finish();
    let mut h2 = std::collections::hash_map::DefaultHasher::new();
    raw.len().hash(&mut h2);
    a.hash(&mut h2);
    let b = h2.finish();
    let stamp = format!("{a:016x}{b:016x}{a:016x}{b:016x}");
    let now_ms = catalog["now_ms"].as_i64().unwrap_or(0);
    let known = extract_quoted_arg(command, "--name").unwrap_or_default();
    let mut frame = format!("kite-catalog-v1\n{stamp}\n{now_ms}\n").into_bytes();
    if known != stamp {
        frame.extend(gzip_json(catalog));
    }
    frame
}

fn extract_quoted_arg(command: &str, flag: &str) -> Option<String> {
    let idx = command.find(flag)?;
    let rest = command[idx + flag.len()..].trim_start();
    if let Some(after_quote) = rest.strip_prefix('\'') {
        let end = after_quote.find('\'')?;
        Some(after_quote[..end].to_string())
    } else {
        rest.split_whitespace().next().map(str::to_owned)
    }
}

fn parse_cursor_position(cursor: &str) -> Option<usize> {
    cursor.split(':').nth(2)?.parse().ok()
}

impl server::Handler for BenchPeer {
    type Error = russh::Error;

    async fn auth_none(&mut self, _: &str) -> Result<Auth, Self::Error> {
        Ok(Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        _: Channel<Msg>,
        reply: server::ChannelOpenHandle,
        _: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let command = String::from_utf8_lossy(data).to_string();
        session.channel_success(channel)?;

        if command == "true" {
            return close_exec(session, channel, 0);
        }
        if command.ends_with("api-version") {
            return finish_json(
                session,
                channel,
                json!({
                    "api": 1,
                    "backendProtocol": kite_agent::composer::BACKEND_PROTOCOL,
                    "harnessApi": 2,
                    "terminalBackend": "none",
                    "terminalBridgeApi": 2
                }),
            );
        }
        if command.contains("catalog-watch") {
            use std::io::Write;
            let catalog = self.catalog.lock().unwrap().clone();
            let frame = json!({
                "stamp": "b".repeat(64),
                "revision": catalog["revision"],
                "now_ms": catalog["now_ms"],
                "changed": catalog["sessions"],
            });
            let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
            gzip.write_all(frame.to_string().as_bytes()).unwrap();
            let bytes = gzip.finish().unwrap();
            let mut wire = (bytes.len() as u32).to_be_bytes().to_vec();
            wire.extend_from_slice(&bytes);
            session.data(channel, wire)?;
            self.channels.insert(channel, (command, Vec::new()));
            return Ok(());
        }
        if command.contains("catalog-read") {
            let catalog = self.catalog.lock().unwrap().clone();
            return finish_bytes(session, channel, encode_catalog_read(&command, &catalog));
        }
        if command.ends_with("catalog-write") {
            self.channels.insert(channel, (command, Vec::new()));
            return Ok(());
        }
        if command.ends_with("harness-scan") {
            return finish_json(
                session,
                channel,
                json!({
                    "providers": [{
                        "id": "antigravity",
                        "managed_chat": true,
                        "models": true,
                        "attachments": true,
                        "skills": false,
                        "usage": false,
                        "pause": false,
                        "terminal": false,
                        "release": true
                    }],
                    "agents": [{
                        "terminal_id": PANE_ID,
                        "name": "Antigravity",
                        "agent": "antigravity",
                        "title": "Long Transcript Benchmark",
                        "agent_status": "idle",
                        "workspace_id": "kite-harness",
                        "tab_id": "kite-harness:bench",
                        "pane_id": PANE_ID,
                        "cwd": "/workspace/Kite",
                        "revision": 1,
                        "launch_pending": false,
                        "interactive_ready": true,
                        "state_change_seq": 1,
                        "agent_session": {
                            "source": "kite:harness",
                            "agent": "antigravity",
                            "kind": "id",
                            "value": THREAD_ID
                        }
                    }]
                }),
            );
        }
        if command.contains("backend history ") {
            let total = self.transcript.records.len();
            let (start, end, stamp) = if let Some(before) = extract_quoted_arg(&command, "--before")
            {
                let cursor_pos = parse_cursor_position(&before).unwrap_or(total).min(total);
                let start = cursor_pos.saturating_sub(self.page_size);
                (
                    start,
                    cursor_pos,
                    format!("bench-page-{start}-{cursor_pos}"),
                )
            } else {
                let start = total.saturating_sub(self.page_size);
                let latest_stamp = format!("bench-latest-{start}-{total}");
                if extract_quoted_arg(&command, "--name").as_deref() == Some(latest_stamp.as_str())
                {
                    // Unchanged re-poll short-circuits via matching stamp.
                    session.data(
                        channel,
                        format!("kite-history-v1\n{latest_stamp}\n").into_bytes(),
                    )?;
                    return close_exec(session, channel, 0);
                }
                (start, total, latest_stamp)
            };
            self.served_pages.fetch_add(1, Ordering::Relaxed);
            let payload = self.transcript.encode_history_page(start, end, &stamp);
            session.data(channel, payload)?;
            return close_exec(session, channel, 0);
        }
        if command.contains("proxy --pane") {
            *self.proxy_channel.lock().unwrap() = Some((channel, session.handle()));
            self.channels.insert(channel, (command, Vec::new()));
            return Ok(());
        }
        if command.contains("notifications") {
            return finish_json(
                session,
                channel,
                json!({"version": 1, "node_id": "bench", "cursor": "", "events": []}),
            );
        }
        if command.contains(" resources") {
            return finish_bytes(
                session,
                channel,
                gzip_json(&json!(kite_app::resources::HostResources::default())),
            );
        }
        if command.contains("session-facts") {
            return finish_bytes(session, channel, gzip_json(&json!({"facts": []})));
        }
        if command.ends_with("account-usage") {
            return finish_json(session, channel, json!([]));
        }
        if command == "/bin/sh -s" {
            self.channels.insert(channel, (command, Vec::new()));
            return Ok(());
        }
        finish_json(session, channel, json!({}))
    }

    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        let Some((command, buffer)) = self.channels.get_mut(&channel) else {
            return Ok(());
        };
        if command == "/bin/sh -s" {
            return close_exec(session, channel, 127);
        }
        buffer.extend_from_slice(data);
        if command.ends_with("catalog-write") {
            if let Ok(mut written) = serde_json::from_slice::<Value>(buffer) {
                written["revision"] = json!(written["revision"].as_u64().unwrap_or(1) + 1);
                *self.catalog.lock().unwrap() = written.clone();
                self.channels.remove(&channel);
                return finish_json(session, channel, written);
            }
            return Ok(());
        }

        // Persistent JSON-RPC stream on `proxy --pane`.
        while let Some(end) = buffer.iter().position(|byte| *byte == b'\n') {
            let line: Vec<u8> = buffer.drain(..=end).collect();
            let Ok(request) = serde_json::from_slice::<Value>(&line) else {
                continue;
            };
            let Some(method) = request["method"].as_str() else {
                continue;
            };
            let result = match method {
                "initialize" => json!({"serverInfo": {"name": "kite-bench-harness"}}),
                "initialized" => continue,
                "model/list" => json!({
                    "data": [{
                        "model": "bench-model",
                        "displayName": "Bench Model",
                        "description": "",
                        "hidden": false,
                        "isDefault": true,
                        "defaultReasoningEffort": "high",
                        "supportedReasoningEfforts": [{"reasoningEffort": "high", "description": "High"}],
                        "inputModalities": ["text"]
                    }],
                    "nextCursor": null
                }),
                "config/read" => json!({
                    "config": {
                        "model": "bench-model",
                        "model_reasoning_effort": "high"
                    }
                }),
                "thread/loaded/list" => json!({"data": [THREAD_ID]}),
                "thread/resume" => json!({"thread": {"id": THREAD_ID, "status": {"type": "idle"}}}),
                "thread/turns/list" => {
                    self.proxy_ready.notify_waiters();
                    json!({"data": [], "nextCursor": null})
                }
                _ => json!({}),
            };
            send_json(
                session,
                channel,
                json!({"id": request["id"], "result": result}),
            )?;
        }
        Ok(())
    }

    async fn channel_eof(
        &mut self,
        channel: ChannelId,
        _: &mut ServerSession,
    ) -> Result<(), Self::Error> {
        self.channels.remove(&channel);
        self.disconnected.store(true, Ordering::Relaxed);
        Ok(())
    }
}

async fn wait_for_snapshot<F>(
    core: &AppCore,
    notify: &Notify,
    timeout: Duration,
    mut predicate: F,
) -> Snapshot
where
    F: FnMut(&Snapshot) -> bool,
{
    let deadline = Instant::now() + timeout;
    loop {
        let notified = notify.notified();
        let snap = core.snapshot();
        if predicate(&snap) {
            return snap;
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        assert!(
            !remaining.is_zero(),
            "timed out waiting for AppCore snapshot condition (len={}, rev={}, loading={}, has_older={})",
            snap.conversation.len(),
            snap.conversation_revision,
            snap.history_status.loading,
            snap.history_status.has_older
        );
        let _ = tokio::time::timeout(remaining.min(Duration::from_millis(50)), notified).await;
    }
}

#[tokio::test]
async fn app_core_20k_paged_prepend_and_200_streaming_tail_updates() {
    const TOTAL_ITEMS: usize = 20_000;
    const PAGE_SIZE: usize = 2_000;
    const STREAM_STEPS: usize = 200;

    let transcript = Arc::new(SyntheticTranscript::generate(TOTAL_ITEMS, BENCH_SEED));
    let key = generate_ed25519("kite-long-transcript-bench").unwrap();
    let secrets = Arc::new(MemorySecrets {
        key: key.private_key_openssh.clone(),
    });
    let notify = Arc::new(Notify::new());
    let observer = Arc::new(NotifyObserver {
        changed: notify.clone(),
        notifications: Arc::new(AtomicU64::new(0)),
    });

    let server_config = Arc::new(server::Config {
        keys: vec![PrivateKey::from_openssh(&key.private_key_openssh).unwrap()],
        auth_rejection_time: Duration::ZERO,
        auth_rejection_time_initial: Some(Duration::ZERO),
        ..Default::default()
    });
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();

    let mut record = kite_agent::sessions::Record::draft(
        SESSION_ID.into(),
        "antigravity".into(),
        "Long Transcript 20k Bench".into(),
        Some("/workspace/Kite".into()),
        1,
    );
    record.terminal_id = PANE_ID.into();
    record.pane_id = PANE_ID.into();
    record.workspace_id = "kite-harness".into();
    record.reference = Some(kite_terminal::api::AgentSession {
        source: "kite:harness".into(),
        agent: "antigravity".into(),
        kind: "id".into(),
        value: THREAD_ID.into(),
    });
    let catalog = Arc::new(Mutex::new(json!({
        "revision": 1,
        "now_ms": 1,
        "sessions": [record]
    })));
    let proxy_channel: Arc<Mutex<Option<(ChannelId, Handle)>>> = Arc::new(Mutex::new(None));
    let proxy_ready = Arc::new(Notify::new());
    let served_pages = Arc::new(AtomicU64::new(0));
    let disconnected = Arc::new(AtomicBool::new(false));

    let server_task = {
        let transcript = transcript.clone();
        let catalog = catalog.clone();
        let proxy_channel = proxy_channel.clone();
        let proxy_ready = proxy_ready.clone();
        let served_pages = served_pages.clone();
        let disconnected = disconnected.clone();
        tokio::spawn(async move {
            loop {
                let Ok((socket, _)) = listener.accept().await else {
                    break;
                };
                let peer = BenchPeer {
                    transcript: transcript.clone(),
                    page_size: PAGE_SIZE,
                    catalog: catalog.clone(),
                    proxy_channel: proxy_channel.clone(),
                    proxy_ready: proxy_ready.clone(),
                    channels: BTreeMap::new(),
                    served_pages: served_pages.clone(),
                    disconnected: disconnected.clone(),
                };
                let config = server_config.clone();
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(config, socket, peer).await {
                        let _ = session.await;
                    }
                });
            }
        })
    };

    let dir = tempfile::tempdir().unwrap();
    let core = AppCore::with_auth(secrets, observer.clone(), AuthRegistry::loopback_for_test());
    core.initialize(
        dir.path().into(),
        "bench-client".into(),
        LegacyImport {
            source: "bench".into(),
            host: Some(SavedHost {
                id: "bench-host".into(),
                host: "127.0.0.1".into(),
                port,
                username: "bench".into(),
                terminal_path: None,
                stream_host: None,
                sunshine_port: 47989,
            }),
            trusted_keys: vec![(format!("127.0.0.1:{port}"), key.public_key_openssh)],
        },
    )
    .await
    .unwrap();

    core.connect("bench-host".into()).await.unwrap();
    let _ = wait_for_snapshot(&core, &notify, Duration::from_secs(10), |s| {
        s.sessions.iter().any(|r| r.id == SESSION_ID)
    })
    .await;
    let open_start = Instant::now();
    core.open_session(SESSION_ID.into()).await.unwrap();

    let initial = wait_for_snapshot(&core, &notify, Duration::from_secs(15), |s| {
        s.conversation.len() == PAGE_SIZE && s.history_status.has_older && !s.history_status.loading
    })
    .await;
    let initial_open_ms = elapsed_ms(open_start);
    let context = initial.conversation_context();
    let mut last_rev = initial.conversation_revision;

    // Initial delta from empty context must perform a clean reset with the trailing 2,000 items.
    let initial_delta = core.conversation_since("", 0);
    assert!(initial_delta.reset);
    assert_eq!(initial_delta.edits.len(), 1);
    assert_eq!(initial_delta.edits[0].items.len(), PAGE_SIZE);
    assert_eq!(
        initial_delta.edits[0].items[0].id,
        transcript.records[TOTAL_ITEMS - PAGE_SIZE].id
    );
    assert_eq!(
        initial_delta.edits[0].items[PAGE_SIZE - 1].id,
        transcript.records[TOTAL_ITEMS - 1].id
    );

    // Phase 1: Prepend 9 older history pages (2,000 items each) until all 20,000 items are loaded.
    let prepend_total_start = Instant::now();
    let mut prepend_page_ms = Vec::new();
    let mut loaded = PAGE_SIZE;
    while loaded < TOTAL_ITEMS {
        let next_loaded = (loaded + PAGE_SIZE).min(TOTAL_ITEMS);
        let expected_added = next_loaded - loaded;
        let expected_start = TOTAL_ITEMS - next_loaded;
        let expected_end = TOTAL_ITEMS - loaded;

        let step_start = Instant::now();
        // `ingest_page` publishes the page immediately before `sync_history` finishes flushing the
        // disk cache, so `sync_job` may still be completing for a few ms; re-request until accepted.
        let page_deadline = Instant::now() + Duration::from_secs(15);
        let snap = loop {
            core.load_older_history(context.clone()).await.unwrap();
            let notified = notify.notified();
            let snap = core.snapshot();
            if snap.conversation.len() == next_loaded && !snap.history_status.loading {
                break snap;
            }
            let remaining = page_deadline.saturating_duration_since(Instant::now());
            assert!(
                !remaining.is_zero(),
                "timed out waiting for older page to reach {next_loaded} items (len={}, rev={}, loading={}, has_older={})",
                snap.conversation.len(),
                snap.conversation_revision,
                snap.history_status.loading,
                snap.history_status.has_older
            );
            let _ = tokio::time::timeout(remaining.min(Duration::from_millis(15)), notified).await;
        };
        prepend_page_ms.push(elapsed_ms(step_start));

        // Incremental journal check: must be an exact head prepend slice, NEVER a full reset!
        let delta = core.conversation_since(&context, last_rev);
        assert!(
            !delta.reset,
            "head prepend to {next_loaded} items must not degrade to full reset"
        );
        assert_eq!(delta.edits.len(), 1);
        assert_eq!(delta.edits[0].at, 0);
        assert_eq!(delta.edits[0].remove, 0);
        assert_eq!(delta.edits[0].items.len(), expected_added);
        assert_eq!(
            delta.edits[0].items[0].id,
            transcript.records[expected_start].id
        );
        assert_eq!(
            delta.edits[0].items[expected_added - 1].id,
            transcript.records[expected_end - 1].id
        );

        last_rev = snap.conversation_revision;
        loaded = next_loaded;
    }
    let prepend_total_ms = elapsed_ms(prepend_total_start);

    // Verify full 20,000-item order, completeness, and zero loss/duplication.
    let full = core.snapshot();
    assert_eq!(full.conversation.len(), TOTAL_ITEMS);
    assert!(full.history_status.complete);
    assert!(!full.history_status.has_older);
    for (idx, item) in full.conversation.iter().enumerate() {
        assert_eq!(
            item.id, transcript.records[idx].id,
            "order mismatch at index {idx}"
        );
        assert_eq!(item.role, transcript.records[idx].role);
    }

    // Ensure the live runtime proxy is ready before starting 200 streaming tail commits.
    let _ = wait_for_snapshot(&core, &notify, Duration::from_secs(10), |s| {
        s.composer.ready
    })
    .await;
    let (channel, handle) = {
        let guard = proxy_channel.lock().unwrap();
        guard
            .as_ref()
            .expect("proxy --pane channel must be established")
            .clone()
    };

    // Phase 2: Stream 200 incremental tail updates on top of the 20,000-item conversation.
    let rev_before_stream = last_rev;
    let stream_id = "stream-reply-20k";
    let start_events = format!(
        "{}\n{}\n",
        json!({"method": "turn/started", "params": {"threadId": THREAD_ID, "turn": {"id": "turn-bench-stream"}}}),
        json!({"method": "item/started", "params": {"threadId": THREAD_ID, "turnId": "turn-bench-stream", "item": {"id": stream_id, "type": "agentMessage", "phase": "final_answer"}}})
    );
    handle
        .data(channel, start_events.into_bytes())
        .await
        .unwrap();

    let stream_chunks = [
        "## 流式性能验证\n\n",
        "正在对 **20,000 条** 长对话尾部执行增量提交，核对 `conversation_since` 仅携带变更切片。\n",
        "- 校验项：无全量回放、顺序保持不变、P95 延迟可控\n",
        "```swift\nlet rows = timeline.entries.count\n```\n",
        "| 阶段 | 结果 |\n| --- | --- |\n| 尾行增量 | 精确切片 |\n\n",
    ];

    let stream_total_start = Instant::now();
    let mut stream_commit_ms = Vec::with_capacity(STREAM_STEPS);
    let mut expected_text = String::new();
    for step in 0..STREAM_STEPS {
        let chunk = format!("[#{step:03}] {}", stream_chunks[step % stream_chunks.len()]);
        expected_text.push_str(&chunk);

        let step_start = Instant::now();
        // Pairing each agentMessage delta with a reasoning item/completed bumps history_revision
        // so watch_client_runtime commits immediately instead of sleeping for the 33ms UI coalesce timer.
        let payload = format!(
            "{}\n{}\n",
            json!({
                "method": "item/agentMessage/delta",
                "params": {
                    "threadId": THREAD_ID,
                    "turnId": "turn-bench-stream",
                    "itemId": stream_id,
                    "delta": chunk
                }
            }),
            json!({
                "method": "item/completed",
                "params": {
                    "threadId": THREAD_ID,
                    "turnId": "turn-bench-stream",
                    "item": {"id": format!("reason-{step}"), "type": "reasoning"}
                }
            })
        );
        handle.data(channel, payload.into_bytes()).await.unwrap();

        let snap = wait_for_snapshot(&core, &notify, Duration::from_secs(10), |s| {
            s.conversation_revision > last_rev
        })
        .await;

        let delta = core.conversation_since(&context, last_rev);
        stream_commit_ms.push(elapsed_ms(step_start));

        assert!(
            !delta.reset,
            "streaming tail step {step} must never degrade to full 20k reset"
        );
        assert_eq!(
            delta.edits.len(),
            1,
            "expected single incremental edit at step {step}"
        );
        let edit = &delta.edits[0];
        assert_eq!(edit.at, TOTAL_ITEMS);
        assert_eq!(edit.remove, usize::from(step > 0));
        assert_eq!(edit.items.len(), 1);
        assert_eq!(edit.items[0].id, stream_id);
        assert_eq!(edit.items[0].text().len(), expected_text.len());
        assert_eq!(snap.conversation.len(), TOTAL_ITEMS + 1);

        last_rev = snap.conversation_revision;
    }
    let stream_total_ms = elapsed_ms(stream_total_start);

    // Phase 3: Journal invariants — no-op pull returns empty edits; evicted revision resets cleanly.
    let noop = core.conversation_since(&context, last_rev);
    assert!(!noop.reset);
    assert!(noop.edits.is_empty());

    let overflow_reset = core.conversation_since(&context, rev_before_stream);
    assert!(
        overflow_reset.reset,
        "200 edits exceed the 128-entry journal window and must cleanly signal reset"
    );
    assert_eq!(overflow_reset.edits.len(), 1);
    assert_eq!(overflow_reset.edits[0].items.len(), TOTAL_ITEMS + 1);
    assert_eq!(
        overflow_reset.edits[0].items[0].id,
        transcript.records[0].id
    );
    assert_eq!(overflow_reset.edits[0].items[TOTAL_ITEMS].id, stream_id);
    assert_eq!(
        overflow_reset.edits[0].items[TOTAL_ITEMS].text(),
        expected_text
    );

    eprintln!(
        "[KITE-RUST-BENCH] scenario=app_core_20k_e2e items={TOTAL_ITEMS} pages={} initial_open_ms={initial_open_ms:.2} prepend_total_ms={prepend_total_ms:.2} prepend_p50_ms={:.2} prepend_p95_ms={:.2} stream_steps={STREAM_STEPS} stream_total_ms={stream_total_ms:.2} stream_p50_ms={:.2} stream_p95_ms={:.2} stream_max_ms={:.2}",
        served_pages.load(Ordering::Relaxed),
        percentile_ms(&prepend_page_ms, 0.50),
        percentile_ms(&prepend_page_ms, 0.95),
        percentile_ms(&stream_commit_ms, 0.50),
        percentile_ms(&stream_commit_ms, 0.95),
        percentile_ms(&stream_commit_ms, 1.0),
    );

    // Generous anti-O(N^2) guardrails (avoids CI wall-clock flakiness).
    assert!(
        prepend_total_ms < 30_000.0,
        "20k prepend pagination regressed severely: {prepend_total_ms:.1}ms"
    );
    assert!(
        stream_total_ms < 30_000.0,
        "200 streaming tail updates on 20k items regressed severely: {stream_total_ms:.1}ms"
    );

    core.disconnect().await.unwrap();
    server_task.abort();
}
