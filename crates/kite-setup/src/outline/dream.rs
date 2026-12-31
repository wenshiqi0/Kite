use super::{
    OutlineApiClient, OutlineBackend,
    index::{
        IndexedKnowledgeEntry, KnowledgeIndexCache, default_index_cache_path, doc_to_indexed_entry,
        entry_similarity, sync_index_from_backend, upsert_cache_entry,
    },
    load_outline_mcp_config,
    schema::{
        KnowledgeMetadata, format_knowledge_markdown_v2, parse_iso8601_unix_secs, unix_now_secs,
        utc_now_iso8601,
    },
};
use crate::{Result, atomic_write};
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    path::{Path, PathBuf},
};

pub const DEFAULT_STALE_STATE_DAYS: u64 = 30;
pub const DEFAULT_STALE_VERIFIED_DAYS: u64 = 90;
const DREAM_DUPLICATE_THRESHOLD: f64 = 0.45;

#[derive(Debug, Clone)]
pub struct SyncIndexOptions {
    pub config_override: Option<PathBuf>,
    pub cache_path: Option<PathBuf>,
}

#[derive(Debug, Clone)]
pub struct DreamOptions {
    pub config_override: Option<PathBuf>,
    pub cache_path: Option<PathBuf>,
    pub project: Option<String>,
    pub repos: Vec<PathBuf>,
    pub stale_state_days: u64,
    pub stale_verified_days: u64,
    pub apply: bool,
    pub sync_index_doc: bool,
    pub emit_prompt: bool,
    pub prompt_out: Option<PathBuf>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DreamEntrySummary {
    pub id: String,
    pub outline_id: String,
    pub project: String,
    pub title: String,
    pub kind: Option<String>,
    pub status: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct BrokenCodeRefFinding {
    pub id: String,
    pub project: String,
    pub title: String,
    pub missing_refs: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StaleEntryFinding {
    pub id: String,
    pub project: String,
    pub title: String,
    pub kind: Option<String>,
    pub updated_at: String,
    pub age_days: i64,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct DuplicateClusterFinding {
    pub project: String,
    pub similarity: f64,
    pub recommended_action: String,
    pub entries: Vec<DreamEntrySummary>,
}

#[derive(Debug, Clone, Serialize)]
pub struct DreamReport {
    pub synced_at: String,
    pub project_filter: Option<String>,
    pub inspected_entries: usize,
    pub draft_inbox: Vec<DreamEntrySummary>,
    pub legacy_metadata: Vec<DreamEntrySummary>,
    pub broken_code_refs: Vec<BrokenCodeRefFinding>,
    pub stale_entries: Vec<StaleEntryFinding>,
    pub duplicate_clusters: Vec<DuplicateClusterFinding>,
    pub synced_index_docs: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt_out: Option<String>,
}

fn to_summary(e: &IndexedKnowledgeEntry) -> DreamEntrySummary {
    DreamEntrySummary {
        id: e.id.clone(),
        outline_id: e.outline_id.clone(),
        project: e.project.clone(),
        title: e.title.clone(),
        kind: e.kind.clone(),
        status: e.status.clone(),
        updated_at: e.updated_at.clone(),
    }
}

/// Extracts a candidate file path from a `code_refs` entry (stripping backticks, `#L...`, `:line`).
fn extract_repo_rel_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('`').trim();
    if trimmed.is_empty()
        || trimmed.starts_with("http://")
        || trimmed.starts_with("https://")
        || trimmed.contains(' ')
    {
        return None;
    }
    let without_hash = trimmed.split('#').next().unwrap_or(trimmed);
    let without_line = match without_hash.rsplit_once(':') {
        Some((head, tail))
            if !tail.is_empty() && tail.chars().all(|c| c.is_ascii_digit() || c == '-') =>
        {
            head
        }
        _ => without_hash,
    };
    let clean = without_line.trim_start_matches("./");
    if clean.is_empty() || (!clean.contains('/') && !clean.contains('.')) {
        return None;
    }
    Some(clean.to_string())
}

pub fn analyze_dream(
    cache: &KnowledgeIndexCache,
    options: &DreamOptions,
    now_unix: i64,
) -> DreamReport {
    let entries: Vec<&IndexedKnowledgeEntry> = cache
        .entries
        .iter()
        .filter(|e| !e.id.starts_with("index-") && e.id != crate::proactive::board::ID)
        .filter(|e| {
            options
                .project
                .as_deref()
                .filter(|p| !p.trim().is_empty())
                .is_none_or(|p| e.project.trim().eq_ignore_ascii_case(p.trim()))
        })
        .collect();

    let mut draft_inbox = Vec::new();
    let mut legacy_metadata = Vec::new();
    let mut broken_code_refs = Vec::new();
    let mut stale_entries = Vec::new();

    for entry in &entries {
        if entry.status == "deprecated" {
            continue;
        }
        if entry.status == "draft" {
            draft_inbox.push(to_summary(entry));
        }
        if entry.legacy || entry.updated_at.trim().is_empty() {
            legacy_metadata.push(to_summary(entry));
        }
        if !options.repos.is_empty() && !entry.code_refs.is_empty() {
            let mut missing = Vec::new();
            for cref in &entry.code_refs {
                if let Some(rel) = extract_repo_rel_path(cref) {
                    let exists = if Path::new(&rel).is_absolute() {
                        Path::new(&rel).exists()
                    } else {
                        options.repos.iter().any(|repo| repo.join(&rel).exists())
                    };
                    if !exists {
                        missing.push(cref.clone());
                    }
                }
            }
            if !missing.is_empty() {
                broken_code_refs.push(BrokenCodeRefFinding {
                    id: entry.id.clone(),
                    project: entry.project.clone(),
                    title: entry.title.clone(),
                    missing_refs: missing,
                });
            }
        }
        if let Some(ts) = parse_iso8601_unix_secs(&entry.updated_at) {
            let age_days = (now_unix - ts) / 86_400;
            let is_state = entry.kind.as_deref() == Some("project_state");
            if is_state && age_days >= options.stale_state_days as i64 {
                stale_entries.push(StaleEntryFinding {
                    id: entry.id.clone(),
                    project: entry.project.clone(),
                    title: entry.title.clone(),
                    kind: entry.kind.clone(),
                    updated_at: entry.updated_at.clone(),
                    age_days,
                    reason: format!("project_state older than {} days", options.stale_state_days),
                });
            } else if !is_state
                && entry.status == "verified"
                && age_days >= options.stale_verified_days as i64
            {
                stale_entries.push(StaleEntryFinding {
                    id: entry.id.clone(),
                    project: entry.project.clone(),
                    title: entry.title.clone(),
                    kind: entry.kind.clone(),
                    updated_at: entry.updated_at.clone(),
                    age_days,
                    reason: format!(
                        "verified entry unrefreshed for {} days",
                        options.stale_verified_days
                    ),
                });
            }
        }
    }

    // Group active entries by project (lowercase key) and find high-overlap pairs.
    let mut by_project: BTreeMap<String, Vec<&IndexedKnowledgeEntry>> = BTreeMap::new();
    for entry in &entries {
        if entry.status != "deprecated" {
            by_project
                .entry(entry.project.to_ascii_lowercase())
                .or_default()
                .push(entry);
        }
    }

    let mut duplicate_clusters = Vec::new();
    for group in by_project.values() {
        for i in 0..group.len() {
            for j in (i + 1)..group.len() {
                let a = group[i];
                let b = group[j];
                let sim = entry_similarity(&a.title, &a.trigger, &a.summary, &a.tags, b);
                if sim >= DREAM_DUPLICATE_THRESHOLD {
                    duplicate_clusters.push(DuplicateClusterFinding {
                        project: a.project.clone(),
                        similarity: (sim * 1000.0).round() / 1000.0,
                        recommended_action: "MERGE_OR_SUPERSEDE".into(),
                        entries: vec![to_summary(a), to_summary(b)],
                    });
                }
            }
        }
    }
    duplicate_clusters.sort_by(|a, b| b.similarity.total_cmp(&a.similarity));

    DreamReport {
        synced_at: cache.synced_at.clone(),
        project_filter: options.project.clone(),
        inspected_entries: entries.len(),
        draft_inbox,
        legacy_metadata,
        broken_code_refs,
        stale_entries,
        duplicate_clusters,
        synced_index_docs: Vec::new(),
        prompt: None,
        prompt_out: None,
    }
}

pub fn render_project_index_body(project: &str, entries: &[&IndexedKnowledgeEntry]) -> String {
    let mut grouped: BTreeMap<&str, Vec<&IndexedKnowledgeEntry>> = BTreeMap::new();
    for e in entries {
        if e.status != "verified" || e.id.starts_with("index-") {
            continue;
        }
        let bucket = e.kind.as_deref().unwrap_or("legacy");
        grouped.entry(bucket).or_default().push(*e);
    }
    let mut lines = vec![
        format!("# `{project}` 共享记忆目录"),
        String::new(),
        format!(
            "由 `kite-setup outline dream --apply --sync-index-doc` 自动生成（UTC `{}`）。",
            utc_now_iso8601()
        ),
        String::new(),
    ];
    let order = [
        ("decision", "架构决策 (`decision`)"),
        ("convention", "协作与编码规范 (`convention`)"),
        ("pitfall", "踩坑根因与规避 (`pitfall`)"),
        ("environment", "环境与拓扑事实 (`environment`)"),
        ("reference", "外部入口指针 (`reference`)"),
        ("project_state", "阶段性约束 (`project_state`)"),
        ("legacy", "待补全历史条目 (`legacy`)"),
    ];
    for (key, heading) in order {
        if let Some(items) = grouped.get(key)
            && !items.is_empty()
        {
            lines.push(format!("## {heading}"));
            lines.push(String::new());
            for item in items {
                if item.id == crate::proactive::board::ID {
                    lines.push(format!(
                        "- [{}]({}) · 查看当前跨项目待办、阻塞与审批",
                        item.title, item.url
                    ));
                    continue;
                }
                let trigger = if item.trigger.is_empty() {
                    item.title.as_str()
                } else {
                    item.trigger.as_str()
                };
                let summary = if item.summary.is_empty() {
                    "(待补全 summary)"
                } else {
                    item.summary.as_str()
                };
                lines.push(format!(
                    "- `{}` **{}** — 触发：{} ｜ 结论：{}",
                    item.id, item.title, trigger, summary
                ));
            }
            lines.push(String::new());
        }
    }
    lines.join("\n")
}

pub fn render_dream_prompt(report: &DreamReport) -> String {
    let mut out = vec![
        "# Kite Shared Memory Dream Consolidation".to_string(),
        String::new(),
        format!("- Synced At: `{}`", report.synced_at),
        format!(
            "- Project Scope: `{}`",
            report.project_filter.as_deref().unwrap_or("all")
        ),
        format!("- Inspected Entries: {}", report.inspected_entries),
        String::new(),
        "## Rules".to_string(),
        "Use `knowledge` MCP tools (`read`, `submit`, `deprecate`) to consolidate only the actionable items below:".to_string(),
        "1. Decide ADD / MERGE / SUPERSEDE / DEPRECATE / DROP for every draft in `draft_inbox`.".to_string(),
        "2. Merge or supersede overlapping pairs in `duplicate_clusters`; never keep competing truth entries.".to_string(),
        "3. Verify each entry in `broken_code_refs` and `stale_entries` against the current repository before promoting or deprecating.".to_string(),
        "4. Upgrade `legacy_metadata` entries with concrete `kind`, `trigger`, `summary`, and `code_refs` when still valid; deprecate obsolete ones.".to_string(),
        "5. Convert any relative dates (e.g. 'yesterday', 'this week') into absolute `YYYY-MM-DD` dates.".to_string(),
        String::new(),
    ];

    if !report.draft_inbox.is_empty() {
        out.push("## Draft Inbox".into());
        for d in report.draft_inbox.iter().take(25) {
            out.push(format!(
                "- `{}` [{}] {} (updated `{}`)",
                d.id, d.project, d.title, d.updated_at
            ));
        }
        out.push(String::new());
    }
    if !report.duplicate_clusters.is_empty() {
        out.push("## Duplicate Clusters".into());
        for c in report.duplicate_clusters.iter().take(20) {
            let pair = c
                .entries
                .iter()
                .map(|e| format!("`{}` ({})", e.id, e.title))
                .collect::<Vec<_>>()
                .join(" <-> ");
            out.push(format!(
                "- [{}] sim={:.2} ({}) : {}",
                c.project, c.similarity, c.recommended_action, pair
            ));
        }
        out.push(String::new());
    }
    if !report.broken_code_refs.is_empty() {
        out.push("## Broken Code Refs".into());
        for b in report.broken_code_refs.iter().take(25) {
            out.push(format!(
                "- `{}` [{}] {} -> missing: {}",
                b.id,
                b.project,
                b.title,
                b.missing_refs.join(", ")
            ));
        }
        out.push(String::new());
    }
    if !report.stale_entries.is_empty() {
        out.push("## Stale Entries".into());
        for s in report.stale_entries.iter().take(25) {
            out.push(format!(
                "- `{}` [{}] {} ({}d: {})",
                s.id, s.project, s.title, s.age_days, s.reason
            ));
        }
        out.push(String::new());
    }
    if !report.legacy_metadata.is_empty() {
        out.push("## Legacy Metadata Entries".into());
        for l in report.legacy_metadata.iter().take(25) {
            out.push(format!(
                "- `{}` [{}] {} (status=`{}`)",
                l.id, l.project, l.title, l.status
            ));
        }
        out.push(String::new());
    }
    out.join("\n")
}

pub(crate) fn run_dream_with_backend(
    backend: &dyn OutlineBackend,
    cache_path: &Path,
    options: &DreamOptions,
) -> Result<DreamReport> {
    let cache = sync_index_from_backend(backend, cache_path)?;
    let mut report = analyze_dream(&cache, options, unix_now_secs());

    if options.apply && options.sync_index_doc {
        let mut by_project: BTreeMap<String, Vec<&IndexedKnowledgeEntry>> = BTreeMap::new();
        for entry in &cache.entries {
            if entry.id.starts_with("index-") {
                continue;
            }
            if options
                .project
                .as_deref()
                .filter(|p| !p.trim().is_empty())
                .is_some_and(|p| !entry.project.trim().eq_ignore_ascii_case(p.trim()))
            {
                continue;
            }
            by_project
                .entry(entry.project.clone())
                .or_default()
                .push(entry);
        }

        let mut col_map = HashMap::new();
        for (project, items) in by_project {
            let index_kid = format!("index-{}", project.to_ascii_lowercase());
            let title = format!("[INDEX] {project} 共享记忆目录");
            let now_utc = utc_now_iso8601();
            let meta = KnowledgeMetadata {
                id: index_kid.clone(),
                kind: Some("reference".into()),
                status: "verified".into(),
                project: project.clone(),
                author: "kite-dream@local".into(),
                tags: vec!["index".into(), "shared-memory".into()],
                updated_at: now_utc,
                trigger: format!("开始处理 {project} 任务前浏览本项目的共享记忆全集"),
                summary: format!("{project} 项目的自动汇总共享记忆目录"),
                sources: vec!["kite-setup outline dream --apply --sync-index-doc".into()],
                code_refs: Vec::new(),
                supersedes: Vec::new(),
                superseded_by: None,
                legacy: false,
            };
            let body = render_project_index_body(&project, &items);
            let md = format_knowledge_markdown_v2(&meta, &body);
            let col_id = backend.ensure_collection(&project)?;
            col_map.insert(col_id.clone(), project.clone());

            let existing_outline_id = cache
                .entries
                .iter()
                .find(|e| e.id == index_kid)
                .map(|e| e.outline_id.clone());
            let doc_data = if let Some(oid) = existing_outline_id {
                backend.rpc(
                    "documents.update",
                    &json!({
                        "id": oid,
                        "collectionId": col_id,
                        "title": title,
                        "text": md,
                        "publish": true,
                    }),
                )?["data"]
                    .clone()
            } else {
                backend.rpc(
                    "documents.create",
                    &json!({
                        "collectionId": col_id,
                        "title": title,
                        "text": md,
                        "publish": true,
                    }),
                )?["data"]
                    .clone()
            };
            let indexed = doc_to_indexed_entry(&doc_data, &col_map, backend.base_url());
            upsert_cache_entry(cache_path, backend.base_url(), indexed);
            report.synced_index_docs.push(index_kid);
        }
    }

    if options.emit_prompt || options.prompt_out.is_some() {
        let prompt = render_dream_prompt(&report);
        if let Some(ref out_path) = options.prompt_out {
            atomic_write(out_path, prompt.as_bytes(), 0o600)?;
            report.prompt_out = Some(out_path.to_string_lossy().into_owned());
        }
        if options.emit_prompt {
            report.prompt = Some(prompt);
        }
    }

    Ok(report)
}

pub fn sync_index(options: &SyncIndexOptions) -> Result<Value> {
    let cfg = load_outline_mcp_config(options.config_override.as_deref())?;
    let client = OutlineApiClient::new(&cfg.url, &cfg.api_key);
    let cache_path = match options.cache_path {
        Some(ref p) => p.clone(),
        None => default_index_cache_path()?,
    };
    let cache = sync_index_from_backend(&client, &cache_path)?;
    let mut by_status: BTreeMap<String, usize> = BTreeMap::new();
    let mut by_kind: BTreeMap<String, usize> = BTreeMap::new();
    let mut by_project: BTreeMap<String, usize> = BTreeMap::new();
    let mut legacy_count = 0usize;
    for e in &cache.entries {
        *by_status.entry(e.status.clone()).or_insert(0) += 1;
        *by_kind
            .entry(e.kind.clone().unwrap_or_else(|| "legacy".into()))
            .or_insert(0) += 1;
        *by_project.entry(e.project.clone()).or_insert(0) += 1;
        if e.legacy {
            legacy_count += 1;
        }
    }
    Ok(json!({
        "ok": true,
        "synced_at": cache.synced_at,
        "cache_path": cache_path.to_string_lossy(),
        "total_entries": cache.entries.len(),
        "legacy_entries": legacy_count,
        "by_project": by_project,
        "by_status": by_status,
        "by_kind": by_kind,
    }))
}

pub fn run_dream(options: &DreamOptions) -> Result<Value> {
    let cfg = load_outline_mcp_config(options.config_override.as_deref())?;
    let client = OutlineApiClient::new(&cfg.url, &cfg.api_key);
    let cache_path = match options.cache_path {
        Some(ref p) => p.clone(),
        None => default_index_cache_path()?,
    };
    let report = run_dream_with_backend(&client, &cache_path, options)?;
    Ok(serde_json::to_value(report)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::outline::mcp::test_support::MockOutlineBackend;
    use std::fs;

    #[test]
    fn dream_detects_drafts_legacy_broken_refs_stale_and_duplicates_and_syncs_index_doc() {
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path().join("repo");
        fs::create_dir_all(repo.join("src")).unwrap();
        fs::write(repo.join("src/live.rs"), "fn main() {}\n").unwrap();

        let backend = MockOutlineBackend::new();
        // 1. Draft entry
        let draft_meta = KnowledgeMetadata {
            id: "d-1".into(),
            kind: Some("pitfall".into()),
            status: "draft".into(),
            project: "kite".into(),
            author: "codex@mac".into(),
            tags: vec!["acp".into()],
            updated_at: "2026-12-06T00:00:00Z".into(),
            trigger: "调试 ACP 握手超时时".into(),
            summary: "排查 ACP 超时草稿".into(),
            sources: vec!["docs/testing.md".into()],
            code_refs: vec!["src/deleted_file.rs:42".into()],
            supersedes: vec![],
            superseded_by: None,
            legacy: false,
        };
        backend.seed_doc(
            "kite",
            "ACP 握手超时草稿",
            &format_knowledge_markdown_v2(&draft_meta, "草稿详情"),
            false,
        );

        // 2. Legacy v1 entry missing kind/trigger/summary
        let legacy_md = concat!(
            "> **Knowledge Metadata** · `knowledge-id: leg-1`\n",
            "> - **Status**: `verified` · **Project**: `kite` · **Author**: `codex@linux`\n",
            "> - **Sources**:\n",
            ">   - commit 123\n\n---\n\n旧正文\n"
        );
        backend.seed_doc("kite", "旧格式历史记录", legacy_md, true);

        // 3. Stale project_state + duplicate pair
        let state_meta = KnowledgeMetadata {
            id: "st-1".into(),
            kind: Some("project_state".into()),
            status: "verified".into(),
            project: "kite".into(),
            author: "codex@mac".into(),
            tags: vec!["acp".into(), "timeout".into()],
            updated_at: "2026-10-01T00:00:00Z".into(),
            trigger: "调试 ACP 握手超时".into(),
            summary: "排查 ACP 超时阶段记录".into(),
            sources: vec!["docs/testing.md".into()],
            code_refs: vec!["src/live.rs#L1-L5".into()],
            supersedes: vec![],
            superseded_by: None,
            legacy: false,
        };
        backend.seed_doc(
            "kite",
            "ACP 握手超时排查记录",
            &format_knowledge_markdown_v2(&state_meta, "阶段记录"),
            true,
        );

        let cache_path = dir.path().join("cache.json");
        let prompt_path = dir.path().join("dream-prompt.md");
        let opts = DreamOptions {
            config_override: None,
            cache_path: Some(cache_path.clone()),
            project: Some("kite".into()),
            repos: vec![repo],
            stale_state_days: 30,
            stale_verified_days: 90,
            apply: true,
            sync_index_doc: true,
            emit_prompt: true,
            prompt_out: Some(prompt_path.clone()),
        };

        let report = run_dream_with_backend(&backend, &cache_path, &opts).unwrap();
        assert_eq!(report.draft_inbox.len(), 1);
        assert_eq!(report.draft_inbox[0].id, "d-1");
        assert!(report.legacy_metadata.iter().any(|e| e.id == "leg-1"));
        assert_eq!(report.broken_code_refs.len(), 1);
        assert_eq!(report.broken_code_refs[0].id, "d-1");
        assert_eq!(
            report.broken_code_refs[0].missing_refs,
            vec!["src/deleted_file.rs:42"]
        );
        assert!(report.stale_entries.iter().any(|e| e.id == "st-1"));
        assert!(!report.duplicate_clusters.is_empty());
        assert_eq!(report.synced_index_docs, vec!["index-kite"]);
        assert!(report.prompt.as_deref().unwrap().contains("Draft Inbox"));
        assert!(prompt_path.is_file());
    }
}
