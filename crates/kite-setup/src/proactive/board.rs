//! One global Outline page, kept separate from the executable schedule.
use super::Store;
use crate::{
    Result, SetupError,
    outline::{
        KnowledgeMetadata, OutlineApiClient, OutlineBackend, format_knowledge_markdown_v2,
        index::{default_index_cache_path, doc_to_indexed_entry, upsert_cache_entry},
        load_outline_mcp_config, parse_outline_markdown,
        schema::format_unix_secs_utc,
    },
    sha256_hex,
};
use kite_proactive::{
    Schedule, Stage, Task,
    todos::{Daily, MAX_CONTEXT_SNAPSHOT_BYTES, Status, public_text, ticket_label},
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    env,
    path::PathBuf,
};

pub(crate) const ID: &str = "auto-dream-global-todos";
const TITLE: &str = "全局待办 · Kite Auto-Dream";
const NOTES: &str = "## 手动备注";

pub(crate) fn default_todo_context_cache_path() -> Result<PathBuf> {
    if let Ok(override_path) = env::var("KITE_TODO_CONTEXT_PATH")
        && !override_path.trim().is_empty()
    {
        return Ok(PathBuf::from(override_path.trim()));
    }
    Ok(crate::user_home()?.join(".cache/kite/todo-context.json"))
}

/// Write the compact, feature-grouped read-only context cache locally so Kite
/// providers can inject up-to-date todos without blocking on Outline network I/O.
pub(super) fn write_context_cache(
    schedule: &Schedule,
    cfg: &Daily,
    execution_enabled: bool,
    now: i64,
) -> Result<()> {
    let snapshot = schedule.board.context_snapshot(cfg, now, execution_enabled);
    let bytes = serde_json::to_vec(&snapshot)?;
    if bytes.len() > MAX_CONTEXT_SNAPSHOT_BYTES {
        return Err(SetupError::Config(format!(
            "todo context cache exceeds {} byte limit (got {} bytes)",
            MAX_CONTEXT_SNAPSHOT_BYTES,
            bytes.len()
        )));
    }
    crate::atomic_write(&default_todo_context_cache_path()?, &bytes, 0o600)?;
    Ok(())
}

fn stage(t: &Task) -> &'static str {
    match t.stage {
        Stage::Scheduled => "等待空闲",
        Stage::Starting | Stage::SendingFinish => "待确认派发",
        Stage::Preparing | Stage::Finishing
            if matches!(
                t.detail.as_deref(),
                Some("waiting_question" | "waiting_approval")
            ) =>
        {
            "等待答复"
        }
        Stage::Preparing => "实现与验证中",
        Stage::AwaitingApproval => "待审批",
        Stage::Ready => "等待收尾",
        Stage::Finishing => "收尾中",
        Stage::Completed => "已完成",
        Stage::Blocked => "受阻",
        Stage::Rejected => "已拒绝",
        Stage::Superseded => "来源已更新",
    }
}

#[derive(Default)]
pub(super) struct Digest {
    body: String,
    pub count: usize,
    pub attention: usize,
    pub completed: usize,
    pub first: Option<String>,
}

pub(super) fn render(s: &Schedule, cfg: &Daily, now: i64) -> Digest {
    let date = |ts| format_unix_secs_utc(cfg.local_time(ts))[..10].to_owned();
    let today = date(now);
    let mut d = Digest::default();
    let mut waiting = Vec::new();
    let mut blocked = Vec::new();
    let mut verifying = Vec::new();
    let mut active = Vec::new();
    let mut closed = Vec::new();
    let mut automated = Vec::new();
    let mut lists = BTreeMap::new();
    let mut items = s.board.open().chain(&s.board.recap).collect::<Vec<_>>();
    items.sort_by_key(|i| (i.due.is_none(), &i.due, std::cmp::Reverse(i.updated)));
    for i in items {
        let due = i.due.as_ref().is_some_and(|day| day <= &today);
        let label = match i.status {
            Status::Done => "完成",
            Status::Cancelled => "取消",
            _ if i.due.as_ref().is_some_and(|day| day < &today) => "已逾期",
            _ if due => "今天到期",
            Status::Waiting => "等你处理",
            Status::Blocked => "受阻",
            Status::Verifying => "等结果",
            Status::Open => "待推进",
        };
        let deadline = i
            .due
            .as_ref()
            .map(|day| format!(" · 到期 {day}"))
            .unwrap_or_default();
        let ticket = ticket_label(&i.ticket).unwrap_or_else(|| {
            if i.source.project == "global" {
                "会话跟进".to_owned()
            } else {
                i.source.project.clone()
            }
        });
        let link =
            if i.ticket.starts_with("https://github.com/") && ticket_label(&i.ticket).is_some() {
                format!("[{ticket}]({})", i.ticket)
            } else {
                ticket.clone()
            };
        if i.status.closed() {
            if i.status == Status::Done {
                d.completed += 1;
            }
            closed.push(format!("* {label} · {link} · {}", i.title));
            continue;
        }
        let mut extras = Vec::new();
        if let Some(owner) = &i.active_owner {
            let state = owner.state.as_deref().unwrap_or("active");
            extras.push(format!(
                "负责人 `{}:{}` ({state})",
                owner.peer,
                &owner.session_id[..owner.session_id.len().min(8)]
            ));
        }
        if let Some(last_ev) = i.verified_history.last() {
            extras.push(format!("历史已验: {}", last_ev.summary));
        }
        if let Some(last_dec) = i.decisions.last() {
            extras.push(format!("裁决: {last_dec}"));
        }
        if let Some(last_ms) = i.milestones.last() {
            extras.push(format!("已推进: {}", last_ms.summary));
        }
        let extra_line = if extras.is_empty() {
            String::new()
        } else {
            format!("\n  * {}", extras.join(" · "))
        };
        if let Some(t) = &i.tracking {
            let groups = lists
                .entry((&t.list, &t.acceptance, &t.session))
                .or_insert_with(BTreeMap::new);
            let group = groups.entry(&t.group).or_insert_with(BTreeMap::new);
            group.insert(
                i.id,
                format!(
                    "* {link} · **{}** · {label}{deadline} · `待办 {}`\n  * {}{}",
                    i.title, i.id, i.next, extra_line
                ),
            );
            d.count += 1;
            if due || matches!(i.status, Status::Waiting | Status::Blocked) {
                d.attention += 1;
            }
            continue;
        }
        let row = format!(
            "* {link} · **{}** · {}{}\n  * {}{}\n  * `待办 {}` · {} 更新 · `{}`",
            i.title,
            label,
            deadline,
            i.next,
            extra_line,
            i.id,
            date(i.updated),
            i.source.key.trim_start_matches("session:")
        );
        let headline = format!("{ticket} · {}。{}", i.title, i.next);
        if due || i.status == Status::Waiting {
            d.first.get_or_insert(headline);
            waiting.push(row);
        } else if i.status == Status::Blocked {
            blocked.push(row);
        } else if i.status == Status::Verifying {
            verifying.push(row);
        } else {
            active.push(row);
        }
    }
    for task in s.tasks.iter().rev().filter(|t| !t.stage.terminal()) {
        let title = if public_text(&task.task, 480) {
            task.task.as_str()
        } else {
            "查看本机调度详情"
        };
        let mut row = format!(
            "* **{}** · {} · {}\n  * `{}` · `{}`",
            title,
            task.source.project,
            stage(task),
            task.id,
            task.source.key
        );
        if task.stage == Stage::AwaitingApproval
            && let Some(rev) = &task.revision
        {
            row.push_str(&format!(
                "\n  * 核对变更后可运行 `kite-setup proactive approve {} {}`",
                task.id, rev
            ));
        }
        if matches!(task.stage, Stage::AwaitingApproval | Stage::Blocked)
            || task.stage.unconfirmed()
            || matches!(
                task.detail.as_deref(),
                Some("waiting_approval" | "waiting_question")
            )
        {
            d.first.get_or_insert_with(|| title.into());
            waiting.push(row);
        } else {
            automated.push(row);
        }
    }
    d.attention += waiting.len() + blocked.len();
    d.count += waiting.len() + blocked.len() + active.len() + automated.len() + verifying.len();
    if d.first.is_none() {
        d.first = s
            .board
            .open()
            .min_by_key(|item| match item.status {
                Status::Open => 0,
                Status::Blocked => 1,
                _ => 2,
            })
            .map(|item| format!("{}。{}", item.title, item.next));
    }
    let period = s
        .board
        .interim_at
        .map(|ts| {
            format!(
                "今日进度截至 {}",
                format_unix_secs_utc(cfg.local_time(ts))[..16].replace('T', " ")
            )
        })
        .or_else(|| {
            s.board
                .summarized_date
                .as_ref()
                .map(|day| format!("最近汇总 {day} 的会话"))
        })
        .or_else(|| {
            cfg.start_date
                .as_ref()
                .map(|day| format!("从 {day} 的会话开始记录"))
        })
        .unwrap_or_else(|| "等待首个完整统计日".into());
    d.body = format!(
        "**{} 项未结 · {} 项需要关注**\n\n{}（UTC{:+03}:{:02}）。按会话里的实际进展跟踪，保留已有的 Issue 或 PR 链接。\n\n",
        d.count,
        d.attention,
        period,
        cfg.utc_offset_minutes / 60,
        cfg.utc_offset_minutes.abs() % 60
    );
    if !s.board.missed_peers.is_empty() {
        let peers = s
            .board
            .missed_peers
            .iter()
            .filter(|p| public_text(p, 150))
            .cloned()
            .collect::<Vec<_>>();
        d.body.push_str(&format!(
            "本次未能读取 {} 的会话，以下为部分结果。\n\n",
            peers.join("、")
        ));
    }
    for ((list, acceptance, session), groups) in lists {
        let total: usize = groups.values().map(BTreeMap::len).sum();
        d.body
            .push_str(&format!("## {list} · {total} 项\n\n{acceptance}\n\n"));
        for (group, entries) in groups {
            d.body.push_str(&format!(
                "### {group}\n\n{}\n\n",
                entries.into_values().collect::<Vec<_>>().join("\n")
            ));
        }
        d.body.push_str(&format!(
            "来源会话 `{}`\n\n",
            session.trim_start_matches("session:")
        ));
    }
    for (heading, lines) in [
        ("需要关注", waiting),
        ("下一步", active),
        ("等待依赖", blocked),
        ("进行中，待复验", verifying),
        ("自动推进", automated),
        ("本轮已处理", closed),
    ] {
        if !lines.is_empty() {
            d.body
                .push_str(&format!("## {heading}\n\n{}\n\n", lines.join("\n")));
        }
    }
    d.body.push_str("每轮复盘所有未结事项。没有新进展的继续提醒，已完成的只在本轮列出。待办不授权执行。可在会话中说明进展，或用 `kite-setup proactive close 编号` 确认完成。手动补充请写在下方。");
    d
}

fn conflict() -> SetupError {
    SetupError::Config("global todo document identity, revision or managed section changed".into())
}

fn split_doc(doc: &Value) -> Result<(&str, &str)> {
    let raw = doc["text"].as_str().ok_or_else(conflict)?;
    if doc["title"] != TITLE
        || !doc["publishedAt"].is_string()
        || !doc["deletedAt"].is_null()
        || !doc["archivedAt"].is_null()
        || parse_outline_markdown(raw, "", "global", TITLE, "")
            .metadata
            .id
            != ID
    {
        return Err(conflict());
    }
    raw.split_once(&format!("\n{NOTES}")).ok_or_else(conflict)
}

fn publish(store: &mut Store, digest: &Digest, hash: &str, now: i64) -> Result<()> {
    let config = load_outline_mcp_config(None)?;
    let client = OutlineApiClient::new(&config.url, &config.api_key);
    let board = &mut store.schedule.board;
    let mut doc_id = board.document_id.clone();
    let mut payload = json!({"title": TITLE, "publish":true});
    // Discover once from live Outline. Never create a second page if the
    // original is missing after being pinned, or adopt an unrelated namesake.
    if doc_id.is_none() {
        let collection = client.ensure_collection("global")?;
        payload["collectionId"] = json!(collection);
        let filter = json!({"collectionId":collection,"statusFilter":["published","draft"]});
        let docs = client.paginate("documents.list", filter.as_object())?;
        for doc in docs {
            if doc["title"] == TITLE
                || doc["text"]
                    .as_str()
                    .and_then(crate::outline::extract_knowledge_id_marker)
                    .as_deref()
                    == Some(ID)
            {
                if doc_id.is_some() {
                    return Err(conflict());
                }
                doc_id = Some(doc["id"].as_str().ok_or_else(conflict)?.to_owned());
            }
        }
    }
    let stamp = format!("snapshot-{}", &hash[..16]);
    let mut notes = String::new();
    let mut recovered = false;
    if let Some(id) = &doc_id {
        let info = client.rpc("documents.info", &json!({"id":id}))?;
        let doc = &info["data"];
        let (generated, manual) = split_doc(doc)?;
        if doc["id"] != id.as_str() {
            return Err(conflict());
        }
        recovered = generated.contains(&stamp);
        if !recovered && board.revision.as_ref() != Some(&sha256_hex(generated.as_bytes())) {
            return Err(conflict());
        }
        notes = manual.trim().to_owned();
        payload["id"] = json!(id);
        if doc["revision"].is_number() {
            payload["lastRevision"] = doc["revision"].clone();
        }
    }
    let meta = KnowledgeMetadata {
        id: ID.into(),
        kind: Some("project_state".into()),
        status: "verified".into(),
        project: "global".into(),
        author: "auto-dream@wen-t10".into(),
        tags: vec!["auto-dream".into(), "todos".into(), stamp.clone()],
        updated_at: format_unix_secs_utc(now),
        trigger: "查看跨项目待办、阻塞、审批或 Auto-Dream 主动跟进进展时".into(),
        summary: "查看待办的下一步、期限、来源、自动执行进度及待审批提交。最新数量以本页为准。"
            .into(),
        sources: vec!["kite-setup proactive status".into()],
        code_refs: vec![],
        supersedes: vec![],
        superseded_by: None,
        legacy: false,
    };
    let body = format!("{}\n\n{NOTES}\n\n{notes}", digest.body);
    payload["text"] = json!(format_knowledge_markdown_v2(&meta, &body));
    let id = if recovered {
        doc_id.unwrap()
    } else {
        let response = client.rpc(
            if doc_id.is_some() {
                "documents.update"
            } else {
                "documents.create"
            },
            &payload,
        )?;
        let saved = response["data"]["id"].as_str().ok_or_else(conflict)?;
        if doc_id.as_deref().is_some_and(|id| id != saved) {
            return Err(conflict());
        }
        saved.to_owned()
    };
    let response = client.rpc("documents.info", &json!({"id":id}))?;
    let doc = &response["data"];
    let (generated, _) = split_doc(doc)?;
    if doc["id"] != id || !generated.contains(&stamp) {
        return Err(conflict());
    }
    let col = doc["collectionId"]
        .as_str()
        .ok_or_else(conflict)?
        .to_owned();
    let entry = doc_to_indexed_entry(
        doc,
        &HashMap::from([(col, "global".into())]),
        client.base_url(),
    );
    board.url = Some(entry.url.clone());
    board.document_id = Some(id);
    board.revision = Some(sha256_hex(generated.as_bytes()));
    board.synced_hash = Some(hash.into());
    board.retry_after = 0;
    upsert_cache_entry(&default_index_cache_path()?, client.base_url(), entry);
    Ok(())
}

pub(super) struct SyncOutcome {
    pub sync: Value,
    pub cache_error: Option<SetupError>,
}

pub(super) fn finalize_delivery(
    cache_error: Option<SetupError>,
    reminder: Result<&'static str>,
) -> Result<&'static str> {
    match (reminder, cache_error) {
        (Ok(status), None) => Ok(status),
        (Ok(_), Some(err)) => Err(err),
        (Err(rem_err), None) => Err(rem_err),
        (Err(rem_err), Some(cache_err)) => Err(SetupError::Config(format!(
            "{rem_err}; todo context cache failed: {cache_err}"
        ))),
    }
}

// Persist local changes and update the local context cache first. Local cache
// write failures are captured and returned to callers only after independent
// Outline sync, retry bookkeeping, and daily reminders complete.
pub(super) fn sync(
    store: &mut Store,
    cfg: &Daily,
    execution_enabled: bool,
    now: i64,
) -> Result<SyncOutcome> {
    let cache_error = write_context_cache(&store.schedule, cfg, execution_enabled, now).err();
    let digest = render(&store.schedule, cfg, now);
    let hash = sha256_hex(digest.body.as_bytes());
    if store.schedule.board.synced_hash.as_ref() == Some(&hash) {
        return Ok(SyncOutcome {
            sync: json!("unchanged"),
            cache_error,
        });
    }
    if store.schedule.board.retry_after > now {
        return Ok(SyncOutcome {
            sync: json!("retry_pending"),
            cache_error,
        });
    }
    let result = match publish(store, &digest, &hash, now) {
        Ok(()) => "published",
        Err(SetupError::Config(_)) => "document_or_config_conflict",
        Err(_) => "sync_failed",
    };
    if result != "published" {
        store.schedule.board.retry_after = now + 900;
    }
    store.save()?;
    Ok(SyncOutcome {
        sync: json!(result),
        cache_error,
    })
}

/// Keep the daily notice compact while covering more than the first blocker.
/// For longer lists rotate the visible slice. The document retains every row.
fn reminder_text(schedule: &Schedule, digest: &Digest, day: i64) -> String {
    let mut open = schedule.board.open().collect::<Vec<_>>();
    if open.len() > 1 {
        open.sort_by_key(|item| (item.due.is_none(), &item.due, item.id));
        let count = open.len();
        if count > 6 {
            open.rotate_left((day * 6).rem_euclid(count as i64) as usize);
            open.truncate(6);
        }
        let limit = 104 / open.len() - 2;
        let mut lines = open
            .iter()
            .map(|item| {
                if item.title.chars().count() > limit {
                    format!(
                        "{}…",
                        item.title.chars().take(limit - 1).collect::<String>()
                    )
                } else {
                    item.title.clone()
                }
            })
            .collect::<Vec<_>>();
        if count > open.len() {
            lines.push(format!("另 {} 项", count - open.len()));
        }
        return lines.join(" · ");
    }
    let text = digest.first.as_deref().unwrap_or("查看自动推进进度");
    if text.chars().count() <= 110 {
        return text.to_owned();
    }
    let prefix = text.chars().take(108).collect::<String>();
    match prefix.rsplit_once('。') {
        Some((sentence, _)) => format!("{sentence}。"),
        None => format!("{prefix}…"),
    }
}

pub(super) fn remind(store: &mut Store, cfg: &Daily, now: i64) -> Result<&'static str> {
    let Some(day) = cfg.reminder_day(now, store.schedule.board.last_reminder_day) else {
        return Ok("not_due");
    };
    let digest = render(&store.schedule, cfg, now);
    if digest.count == 0 {
        return Ok("empty");
    }
    let mut title = format!(
        "全局待办 · {} 项未结，{} 项需关注",
        digest.count, digest.attention
    );
    if digest.completed > 0 {
        title.push_str(&format!("，本轮完成 {} 项", digest.completed));
    }
    let top = reminder_text(&store.schedule, &digest, day);
    let result = if let Some(session) = &cfg.inbox_session {
        // The running Node alone owns its journal. It validates the navigation
        // target and deduplicates the date even if we crash before Store::save.
        let notice = json!({"session_id":session,"day":day,"created":now,"title":format!("{title} · {top}")});
        crate::atomic_write(
            &crate::user_home()?.join(".local/state/kite/node/proactive-reminder.json"),
            &serde_json::to_vec(&notice)?,
            0o600,
        )?;
        "inbox_queued"
    } else {
        let url = store
            .schedule
            .board
            .url
            .as_deref()
            .unwrap_or("kite-setup proactive status");
        crate::run_cmd(
            "notify-send",
            &["--app-name=Kite", "--", &title, &format!("{top}\n{url}")],
            &[],
            None,
        )
        .map_err(|_| SetupError::Config("desktop notification unavailable".into()))?;
        "desktop_sent"
    };
    store.schedule.board.last_reminder_day = Some(day);
    store.save()?;
    Ok(result)
}
