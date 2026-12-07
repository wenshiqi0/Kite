use super::{
    OutlineApiClient, OutlineBackend,
    index::{
        DEFAULT_INDEX_TTL_SECS, KnowledgeIndexCache, RemoteSearchHit, default_index_cache_path,
        doc_to_indexed_entry, find_similar_candidates, fuse_hybrid_results, load_or_sync_index,
        matches_filters, search_local_index, sync_index_from_backend, upsert_cache_entry,
    },
    load_outline_mcp_config,
    schema::{
        KnowledgeMetadata, KnowledgeStatus, apply_deprecation, extract_knowledge_id_marker,
        format_knowledge_markdown_v2, parse_outline_markdown, utc_now_iso8601,
        validate_submit_payload,
    },
};
use crate::{Result, SetupError, atomic_write, random_hex, sha256_hex, user_home};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs,
    io::{self, BufRead, Write},
    path::{Path, PathBuf},
};

const MAX_IDEMPOTENCY_ENTRIES: usize = 512;

#[derive(Debug, Clone)]
pub(crate) struct McpRuntimePaths {
    pub index_cache: PathBuf,
    pub idempotency_store: PathBuf,
}

impl McpRuntimePaths {
    pub fn default_paths() -> Result<Self> {
        let home = user_home()?;
        let idempotency_store = std::env::var("KITE_KNOWLEDGE_IDEMPOTENCY_PATH")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".local/state/kite/knowledge-idempotency.json"));
        Ok(Self {
            index_cache: default_index_cache_path()?,
            idempotency_store,
        })
    }

    pub fn with_overrides(
        cache_override: Option<&Path>,
        idempotency_override: Option<&Path>,
    ) -> Result<Self> {
        let mut paths = Self::default_paths()?;
        if let Some(c) = cache_override {
            paths.index_cache = c.to_path_buf();
        }
        if let Some(i) = idempotency_override {
            paths.idempotency_store = i.to_path_buf();
        }
        Ok(paths)
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct PersistedIdempotencyFile {
    version: u32,
    entries: Vec<(String, Value)>,
}

pub(crate) struct IdempotencyStore {
    path: PathBuf,
    entries: Vec<(String, Value)>,
}

impl IdempotencyStore {
    pub fn load(path: PathBuf) -> Self {
        let entries = fs::read_to_string(&path)
            .ok()
            .and_then(|raw| serde_json::from_str::<PersistedIdempotencyFile>(&raw).ok())
            .filter(|f| f.version == 2)
            .map(|f| f.entries)
            .unwrap_or_default();
        Self { path, entries }
    }

    pub fn get(&self, key: &str) -> Option<&Value> {
        self.entries
            .iter()
            .rev()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
    }

    pub fn insert(&mut self, key: String, value: Value) {
        self.entries.retain(|(k, _)| k != &key);
        self.entries.push((key, value));
        if self.entries.len() > MAX_IDEMPOTENCY_ENTRIES {
            let drop_n = self.entries.len() - MAX_IDEMPOTENCY_ENTRIES;
            self.entries.drain(0..drop_n);
        }
        let payload = PersistedIdempotencyFile {
            version: 2,
            entries: self.entries.clone(),
        };
        if let Ok(text) = serde_json::to_string_pretty(&payload) {
            let _ = atomic_write(&self.path, format!("{text}\n").as_bytes(), 0o600);
        }
    }
}

pub(crate) fn mcp_tools_schema() -> Value {
    json!([
        {
            "name": "list_index",
            "description": "Browse the compact shared-knowledge index (`id`, `kind`, `status`, `updated_at`, `trigger`, `summary`) without guessing search keywords. Call this before creating a new entry.",
            "annotations": { "readOnlyHint": true, "destructiveHint": false, "openWorldHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "project": { "type": ["string", "null"], "default": null },
                    "kind": {
                        "type": ["string", "null"],
                        "enum": ["decision", "pitfall", "convention", "environment", "reference", "project_state", null],
                        "default": null
                    },
                    "status": {
                        "type": "string",
                        "enum": ["verified", "draft", "deprecated", "all"],
                        "default": "verified"
                    },
                    "include_deprecated": { "type": "boolean", "default": false },
                    "limit": { "type": "integer", "default": 50 },
                    "refresh": { "type": "boolean", "default": false }
                }
            }
        },
        {
            "name": "search",
            "description": "Hybrid CJK + Latin search over shared knowledge (combines Outline remote search with local CJK bigram BM25 index via RRF). Returns metadata, status, kind, trigger, summary, and revision.",
            "annotations": { "readOnlyHint": true, "destructiveHint": false, "openWorldHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": { "type": "string" },
                    "project": { "type": ["string", "null"], "default": null },
                    "kind": {
                        "type": ["string", "null"],
                        "enum": ["decision", "pitfall", "convention", "environment", "reference", "project_state", null],
                        "default": null
                    },
                    "status": {
                        "type": "string",
                        "enum": ["verified", "draft", "all"],
                        "default": "verified"
                    },
                    "include_deprecated": { "type": "boolean", "default": false },
                    "limit": { "type": "integer", "default": 10 }
                },
                "required": ["query"]
            }
        },
        {
            "name": "read",
            "description": "Read a shared-knowledge entry by Outline document ID or knowledge-id. Returns separated structured `metadata`, clean `body` (header stripped), and SHA-256 `revision` for CAS updates.",
            "annotations": { "readOnlyHint": true, "destructiveHint": false, "openWorldHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" }
                },
                "required": ["id"]
            }
        },
        {
            "name": "submit",
            "description": "Create or update structured shared knowledge (v2). Requires `kind`, `trigger`, `summary`, `body`, `author`, concrete `sources`, and `idempotency_key`. Updating an existing `id` REQUIRES `expected_revision` from `read`. Creating a new entry checks for similar existing entries first unless `supersedes` or `force_new: true` is set.",
            "annotations": { "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "entry": {
                        "type": "object",
                        "properties": {
                            "id": { "type": ["string", "null"], "default": null },
                            "expected_revision": { "type": ["string", "null"], "default": null },
                            "idempotency_key": { "type": "string" },
                            "title": { "type": "string" },
                            "kind": {
                                "type": "string",
                                "enum": ["decision", "pitfall", "convention", "environment", "reference", "project_state"]
                            },
                            "trigger": { "type": "string" },
                            "summary": { "type": "string" },
                            "body": { "type": "string" },
                            "project": { "type": "string", "default": "global" },
                            "status": {
                                "type": "string",
                                "enum": ["draft", "verified", "deprecated"],
                                "default": "verified"
                            },
                            "author": { "type": "string" },
                            "tags": { "type": "array", "items": { "type": "string" } },
                            "sources": {
                                "type": "array",
                                "items": { "type": "string" },
                                "description": "Verifiable evidence pointers; prefer repo-relative paths (e.g. docs/foo.md:12), portable ~/..., commit hashes, or URLs (never /tmp, /var/folders, /Users, or /home paths)."
                            },
                            "code_refs": {
                                "type": "array",
                                "items": { "type": "string" },
                                "description": "Optional repo-relative code paths (no leading / or ..)."
                            },
                            "supersedes": { "type": "array", "items": { "type": "string" } },
                            "force_new": { "type": "boolean", "default": false }
                        },
                        "required": ["title", "kind", "trigger", "summary", "body", "author", "sources", "idempotency_key"]
                    }
                },
                "required": ["entry"]
            }
        },
        {
            "name": "deprecate",
            "description": "Mark an existing shared-knowledge entry as deprecated with an explicit reason and optional `superseded_by` pointer. Rewrites summary and trigger to avoid misleading readers and archives the prior body under a historical section. Requires `expected_revision` from `read`.",
            "annotations": { "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false },
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": { "type": "string" },
                    "expected_revision": { "type": "string" },
                    "reason": { "type": "string" },
                    "superseded_by": { "type": ["string", "null"], "default": null },
                    "author": { "type": "string" }
                },
                "required": ["id", "expected_revision", "reason", "author"]
            }
        }
    ])
}

fn find_doc_by_id_or_kid(
    backend: &dyn OutlineBackend,
    cache: Option<&KnowledgeIndexCache>,
    id: &str,
) -> Result<Value> {
    if let Some(c) = cache
        && let Some(hit) = c.entries.iter().find(|e| e.id == id || e.outline_id == id)
        && let Ok(resp) = backend.rpc("documents.info", &json!({ "id": hit.outline_id }))
        && let Some(data) = resp.get("data")
    {
        return Ok(data.clone());
    }
    if let Ok(resp) = backend.rpc("documents.info", &json!({ "id": id }))
        && let Some(data) = resp.get("data")
    {
        return Ok(data.clone());
    }
    if let Ok(hits) = backend.rpc("documents.search", &json!({ "query": id, "limit": 25 }))
        && let Some(arr) = hits.get("data").and_then(Value::as_array)
    {
        for item in arr {
            let doc = item.get("document").unwrap_or(item);
            let text = doc.get("text").and_then(Value::as_str).unwrap_or("");
            if extract_knowledge_id_marker(text).as_deref() == Some(id) {
                return Ok(doc.clone());
            }
        }
    }
    Err(SetupError::Config(format!(
        "knowledge entry `{id}` not found"
    )))
}

fn collection_map(backend: &dyn OutlineBackend) -> HashMap<String, String> {
    backend
        .paginate("collections.list", None)
        .unwrap_or_default()
        .iter()
        .filter_map(|c| {
            Some((
                c.get("id")?.as_str()?.to_string(),
                c.get("name")?.as_str()?.to_string(),
            ))
        })
        .collect()
}

fn format_full_url(base_url: &str, doc: &Value) -> String {
    let raw = doc.get("url").and_then(Value::as_str).unwrap_or("");
    if raw.starts_with("http://") || raw.starts_with("https://") {
        raw.to_string()
    } else {
        format!("{}{}", base_url.trim_end_matches('/'), raw)
    }
}

pub(crate) fn handle_mcp_tool_call(
    backend: &dyn OutlineBackend,
    paths: &McpRuntimePaths,
    idempotency: &mut IdempotencyStore,
    tool_name: &str,
    args: &Value,
) -> Result<Value> {
    match tool_name {
        "list_index" => {
            let project = args
                .get("project")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty());
            let kind = args
                .get("kind")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty());
            let status = args
                .get("status")
                .and_then(Value::as_str)
                .unwrap_or("verified");
            let include_deprecated = args
                .get("include_deprecated")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .unwrap_or(50)
                .clamp(1, 200) as usize;
            let refresh = args
                .get("refresh")
                .and_then(Value::as_bool)
                .unwrap_or(false);

            let cache =
                load_or_sync_index(backend, &paths.index_cache, DEFAULT_INDEX_TTL_SECS, refresh)?;

            let filtered: Vec<Value> = cache
                .entries
                .iter()
                .filter(|e| matches_filters(e, project, kind, status, include_deprecated))
                .take(limit)
                .map(|e| {
                    json!({
                        "id": e.id,
                        "outline_id": e.outline_id,
                        "project": e.project,
                        "kind": e.kind,
                        "status": e.status,
                        "title": e.title,
                        "trigger": e.trigger,
                        "summary": e.summary,
                        "tags": e.tags,
                        "updated_at": e.updated_at,
                        "code_refs": e.code_refs,
                        "legacy": e.legacy,
                        "url": e.url,
                    })
                })
                .collect();

            Ok(json!({
                "project": project,
                "status_filter": status,
                "synced_at": cache.synced_at,
                "total": filtered.len(),
                "entries": filtered,
            }))
        }
        "search" => {
            let query = args
                .get("query")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`query` is required".into()))?;
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .unwrap_or(10)
                .clamp(1, 25) as usize;
            let include_deprecated = args
                .get("include_deprecated")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let project_filter = args
                .get("project")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty());
            let kind_filter = args
                .get("kind")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty());
            let status_filter = args
                .get("status")
                .and_then(Value::as_str)
                .unwrap_or("verified");

            let cache =
                load_or_sync_index(backend, &paths.index_cache, DEFAULT_INDEX_TTL_SECS, false)?;
            let local_hits = search_local_index(
                &cache,
                query,
                project_filter,
                kind_filter,
                status_filter,
                include_deprecated,
                limit * 2,
            );

            // Remote Outline search (non-fatal if empty/CJK misses; filtered consistently with local).
            let mut remote_hits = Vec::new();
            let col_id_to_name = collection_map(backend);
            let mut req = json!({ "query": query, "limit": limit * 2 });
            let mut skip_remote = false;
            if let Some(proj) = project_filter {
                if let Some((cid, _)) = col_id_to_name
                    .iter()
                    .find(|(_, name)| name.trim().eq_ignore_ascii_case(proj.trim()))
                {
                    req["collectionId"] = json!(cid);
                } else {
                    skip_remote = true;
                }
            }
            if !skip_remote
                && let Ok(resp) = backend.rpc("documents.search", &req)
                && let Some(arr) = resp.get("data").and_then(Value::as_array)
            {
                for row in arr {
                    let doc = row.get("document").unwrap_or(row);
                    let indexed = doc_to_indexed_entry(doc, &col_id_to_name, backend.base_url());
                    if !matches_filters(
                        &indexed,
                        project_filter,
                        kind_filter,
                        status_filter,
                        include_deprecated,
                    ) {
                        continue;
                    }
                    let snippet = row
                        .get("context")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    remote_hits.push(RemoteSearchHit {
                        id: indexed.id,
                        outline_id: indexed.outline_id,
                        title: indexed.title,
                        project: indexed.project,
                        kind: indexed.kind,
                        status: indexed.status,
                        author: indexed.author,
                        tags: indexed.tags,
                        updated_at: indexed.updated_at,
                        trigger: indexed.trigger,
                        summary: indexed.summary,
                        code_refs: indexed.code_refs,
                        revision: indexed.revision,
                        snippet,
                        url: indexed.url,
                    });
                }
            }

            let fused = fuse_hybrid_results(remote_hits, local_hits, limit);
            Ok(json!({
                "query": query,
                "synced_at": cache.synced_at,
                "results": fused,
            }))
        }
        "read" => {
            let id = args
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`id` is required".into()))?;
            let cache =
                load_or_sync_index(backend, &paths.index_cache, DEFAULT_INDEX_TTL_SECS, false).ok();
            let doc = match find_doc_by_id_or_kid(backend, cache.as_ref(), id) {
                Ok(d) => d,
                Err(_) => {
                    let fresh = sync_index_from_backend(backend, &paths.index_cache).ok();
                    find_doc_by_id_or_kid(backend, fresh.as_ref(), id)?
                }
            };
            let col_id_to_name = collection_map(backend);
            let raw_text = doc.get("text").and_then(Value::as_str).unwrap_or("");
            let doc_id = doc.get("id").and_then(Value::as_str).unwrap_or("");
            let title = doc.get("title").and_then(Value::as_str).unwrap_or("");
            let cid = doc
                .get("collectionId")
                .and_then(Value::as_str)
                .unwrap_or("");
            let project = col_id_to_name
                .get(cid)
                .cloned()
                .unwrap_or_else(|| "global".into());
            let doc_updated = doc.get("updatedAt").and_then(Value::as_str).unwrap_or("");
            let parsed = parse_outline_markdown(raw_text, doc_id, &project, title, doc_updated);

            Ok(json!({
                "id": parsed.metadata.id,
                "outline_id": doc_id,
                "title": title,
                "project": project,
                "revision": sha256_hex(raw_text.as_bytes()),
                "updated_at": parsed.metadata.updated_at,
                "url": format_full_url(backend.base_url(), &doc),
                "metadata": parsed.metadata,
                "body": parsed.body,
            }))
        }
        "submit" => {
            let entry_obj = args
                .get("entry")
                .and_then(Value::as_object)
                .ok_or_else(|| SetupError::Config("`entry` object is required".into()))?;
            let validated = validate_submit_payload(entry_obj)?;

            if let Some(cached) = idempotency.get(&validated.idempotency_key) {
                return Ok(cached.clone());
            }

            let cache =
                load_or_sync_index(backend, &paths.index_cache, DEFAULT_INDEX_TTL_SECS, false)?;
            let col_id_to_name = collection_map(backend);
            let col_id = backend.ensure_collection(&validated.project)?;
            let now_utc = utc_now_iso8601();

            let display_title = if validated.status == KnowledgeStatus::Deprecated
                && !validated.title.starts_with("[DEPRECATED]")
            {
                format!("[DEPRECATED] {}", validated.title)
            } else {
                validated.title.clone()
            };
            let publish = validated.status != KnowledgeStatus::Draft;

            let existing_doc = if let Some(ref target_id) = validated.id {
                find_doc_by_id_or_kid(backend, Some(&cache), target_id).ok()
            } else {
                None
            };

            let (doc_data, final_kid) = if let Some(existing) = existing_doc {
                let target_id = validated.id.as_deref().unwrap_or("");
                let cur_text = existing.get("text").and_then(Value::as_str).unwrap_or("");
                let cur_rev = sha256_hex(cur_text.as_bytes());
                let Some(ref exp) = validated.expected_revision else {
                    return Err(SetupError::Config(format!(
                        "`expected_revision` is required when updating existing entry `{target_id}`; call `read` first (current revision: {cur_rev})"
                    )));
                };
                if exp != &cur_rev {
                    return Err(SetupError::Config(format!(
                        "revision conflict for `{target_id}`: expected {exp}, current {cur_rev}; call `read` and merge first"
                    )));
                }
                let existing_doc_id = existing
                    .get("id")
                    .and_then(Value::as_str)
                    .unwrap_or(target_id);
                let kid =
                    extract_knowledge_id_marker(cur_text).unwrap_or_else(|| target_id.to_string());
                let meta = KnowledgeMetadata {
                    id: kid.clone(),
                    kind: Some(validated.kind.as_str().to_string()),
                    status: validated.status.as_str().to_string(),
                    project: validated.project.clone(),
                    author: validated.author.clone(),
                    tags: validated.tags.clone(),
                    updated_at: now_utc.clone(),
                    trigger: validated.trigger.clone(),
                    summary: validated.summary.clone(),
                    sources: validated.sources.clone(),
                    code_refs: validated.code_refs.clone(),
                    supersedes: validated.supersedes.clone(),
                    superseded_by: None,
                    legacy: false,
                };
                let formatted = format_knowledge_markdown_v2(&meta, &validated.body);
                let updated = backend.rpc(
                    "documents.update",
                    &json!({
                        "id": existing_doc_id,
                        "collectionId": col_id,
                        "title": display_title,
                        "text": formatted,
                        "publish": publish,
                    }),
                )?;
                (updated["data"].clone(), kid)
            } else {
                // Creating a new entry: check pre-write duplicate candidates unless bypassed.
                if !validated.force_new && validated.supersedes.is_empty() {
                    let similar = find_similar_candidates(
                        &cache,
                        &validated.project,
                        &validated.title,
                        &validated.trigger,
                        &validated.summary,
                        &validated.tags,
                        &validated.body,
                        validated.id.as_deref(),
                    );
                    if !similar.is_empty() {
                        let detail = json!({
                            "error": "duplicate_candidate",
                            "message": "Similar shared-knowledge entries already exist in this project. Call `read` and update the existing entry with `id` + `expected_revision`, pass `supersedes: [<old_id>]` to replace it, or set `force_new: true` if genuinely distinct.",
                            "candidates": similar,
                        });
                        return Err(SetupError::Config(serde_json::to_string_pretty(&detail)?));
                    }
                }
                let new_kid = match validated.id {
                    Some(ref requested) => requested.clone(),
                    None => random_hex(16)?,
                };
                let meta = KnowledgeMetadata {
                    id: new_kid.clone(),
                    kind: Some(validated.kind.as_str().to_string()),
                    status: validated.status.as_str().to_string(),
                    project: validated.project.clone(),
                    author: validated.author.clone(),
                    tags: validated.tags.clone(),
                    updated_at: now_utc.clone(),
                    trigger: validated.trigger.clone(),
                    summary: validated.summary.clone(),
                    sources: validated.sources.clone(),
                    code_refs: validated.code_refs.clone(),
                    supersedes: validated.supersedes.clone(),
                    superseded_by: None,
                    legacy: false,
                };
                let formatted = format_knowledge_markdown_v2(&meta, &validated.body);
                let created = backend.rpc(
                    "documents.create",
                    &json!({
                        "collectionId": col_id,
                        "title": display_title,
                        "text": formatted,
                        "publish": publish,
                    }),
                )?;
                (created["data"].clone(), new_kid)
            };

            let mut updated_cols = col_id_to_name;
            updated_cols.insert(col_id.clone(), validated.project.clone());
            let indexed_new = doc_to_indexed_entry(&doc_data, &updated_cols, backend.base_url());
            upsert_cache_entry(&paths.index_cache, backend.base_url(), indexed_new);

            // Auto-deprecate superseded entries.
            let mut superseded_ids = Vec::new();
            for old_id in &validated.supersedes {
                if old_id == &final_kid {
                    continue;
                }
                if let Ok(old_doc) = find_doc_by_id_or_kid(backend, Some(&cache), old_id) {
                    let old_outline_id = old_doc.get("id").and_then(Value::as_str).unwrap_or("");
                    let old_title = old_doc.get("title").and_then(Value::as_str).unwrap_or("");
                    let old_raw = old_doc.get("text").and_then(Value::as_str).unwrap_or("");
                    let old_cid = old_doc
                        .get("collectionId")
                        .and_then(Value::as_str)
                        .unwrap_or(&col_id);
                    let old_proj = updated_cols
                        .get(old_cid)
                        .cloned()
                        .unwrap_or_else(|| validated.project.clone());
                    let mut parsed_old =
                        parse_outline_markdown(old_raw, old_outline_id, &old_proj, old_title, "");
                    let dep_title = if old_title.starts_with("[DEPRECATED]") {
                        old_title.to_string()
                    } else {
                        format!("[DEPRECATED] {old_title}")
                    };
                    let dep_body = apply_deprecation(
                        &mut parsed_old.metadata,
                        &parsed_old.body,
                        &now_utc,
                        None,
                        &format!("Superseded by `{final_kid}` ({})", validated.title),
                        Some(final_kid.as_str()),
                    );
                    let dep_md = format_knowledge_markdown_v2(&parsed_old.metadata, &dep_body);
                    if let Ok(updated_old) = backend.rpc(
                        "documents.update",
                        &json!({
                            "id": old_outline_id,
                            "collectionId": old_cid,
                            "title": dep_title,
                            "text": dep_md,
                            "publish": true,
                        }),
                    ) {
                        let indexed_old = doc_to_indexed_entry(
                            &updated_old["data"],
                            &updated_cols,
                            backend.base_url(),
                        );
                        upsert_cache_entry(&paths.index_cache, backend.base_url(), indexed_old);
                        superseded_ids.push(parsed_old.metadata.id);
                    }
                }
            }

            let saved_text = doc_data.get("text").and_then(Value::as_str).unwrap_or("");
            let saved_doc_id = doc_data.get("id").and_then(Value::as_str).unwrap_or("");
            let saved_kid =
                extract_knowledge_id_marker(saved_text).unwrap_or_else(|| final_kid.clone());
            let result = json!({
                "entry": {
                    "id": saved_kid,
                    "outline_id": saved_doc_id,
                    "project": validated.project,
                    "kind": validated.kind.as_str(),
                    "status": validated.status.as_str(),
                    "title": display_title,
                    "updated_at": now_utc,
                    "url": format_full_url(backend.base_url(), &doc_data),
                },
                "revision": sha256_hex(saved_text.as_bytes()),
                "superseded": superseded_ids,
            });
            idempotency.insert(validated.idempotency_key, result.clone());
            Ok(result)
        }
        "deprecate" => {
            let id = args
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`id` is required".into()))?;
            let expected_rev = args
                .get("expected_revision")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`expected_revision` is required".into()))?;
            let reason = args
                .get("reason")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`reason` is required".into()))?;
            let author = args
                .get("author")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| SetupError::Config("`author` is required".into()))?;
            let superseded_by = args
                .get("superseded_by")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);

            let cache =
                load_or_sync_index(backend, &paths.index_cache, DEFAULT_INDEX_TTL_SECS, false).ok();
            let existing = find_doc_by_id_or_kid(backend, cache.as_ref(), id)?;
            let cur_text = existing.get("text").and_then(Value::as_str).unwrap_or("");
            let cur_rev = sha256_hex(cur_text.as_bytes());
            if expected_rev != cur_rev {
                return Err(SetupError::Config(format!(
                    "revision conflict for `{id}`: expected {expected_rev}, current {cur_rev}; call `read` first"
                )));
            }

            let col_id_to_name = collection_map(backend);
            let existing_doc_id = existing.get("id").and_then(Value::as_str).unwrap_or(id);
            let old_title = existing.get("title").and_then(Value::as_str).unwrap_or(id);
            let cid = existing
                .get("collectionId")
                .and_then(Value::as_str)
                .unwrap_or("");
            let project = col_id_to_name
                .get(cid)
                .cloned()
                .unwrap_or_else(|| "global".into());
            let now_utc = utc_now_iso8601();

            let mut parsed =
                parse_outline_markdown(cur_text, existing_doc_id, &project, old_title, "");
            let dep_title = if old_title.starts_with("[DEPRECATED]") {
                old_title.to_string()
            } else {
                format!("[DEPRECATED] {old_title}")
            };
            let dep_body = apply_deprecation(
                &mut parsed.metadata,
                &parsed.body,
                &now_utc,
                Some(author),
                reason,
                superseded_by.as_deref(),
            );
            let dep_md = format_knowledge_markdown_v2(&parsed.metadata, &dep_body);

            let updated = backend.rpc(
                "documents.update",
                &json!({
                    "id": existing_doc_id,
                    "collectionId": cid,
                    "title": dep_title,
                    "text": dep_md,
                    "publish": true,
                }),
            )?;
            let doc_data = &updated["data"];
            let indexed = doc_to_indexed_entry(doc_data, &col_id_to_name, backend.base_url());
            upsert_cache_entry(&paths.index_cache, backend.base_url(), indexed);

            let saved_text = doc_data.get("text").and_then(Value::as_str).unwrap_or("");
            Ok(json!({
                "entry": {
                    "id": parsed.metadata.id,
                    "outline_id": existing_doc_id,
                    "project": project,
                    "status": "deprecated",
                    "title": dep_title,
                    "updated_at": now_utc,
                    "superseded_by": superseded_by,
                    "url": format_full_url(backend.base_url(), doc_data),
                },
                "revision": sha256_hex(saved_text.as_bytes()),
            }))
        }
        other => Err(SetupError::Config(format!("unknown tool `{other}`"))),
    }
}

pub fn run_mcp_stdio(config_override: Option<&Path>) -> Result<()> {
    run_mcp_stdio_with_paths(config_override, None, None)
}

pub fn run_mcp_stdio_with_paths(
    config_override: Option<&Path>,
    cache_override: Option<&Path>,
    idempotency_override: Option<&Path>,
) -> Result<()> {
    let cfg = load_outline_mcp_config(config_override)?;
    let client = OutlineApiClient::new(&cfg.url, &cfg.api_key);
    let paths = McpRuntimePaths::with_overrides(cache_override, idempotency_override)?;
    let mut idempotency = IdempotencyStore::load(paths.idempotency_store.clone());

    let stdin = io::stdin();
    let mut stdout = io::stdout().lock();
    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let msg: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => continue,
        };
        let Some(id) = msg.get("id").cloned() else {
            continue;
        };
        if id.is_null() {
            continue;
        }
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
        let response = match method {
            "ping" => json!({ "jsonrpc": "2.0", "id": id, "result": {} }),
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "serverInfo": { "name": "kite-outline-knowledge", "version": "2.0.0" },
                    "capabilities": { "tools": {} },
                    "instructions": "Centralized shared memory v2 backed by Outline with local CJK hybrid search. Call `list_index` or `search` first, `read` before relying on or editing an entry, `submit` structured conclusions (`kind`, `trigger`, `summary`, `body`, `author`, concrete `sources`, optional `code_refs`/`supersedes`; updating an existing `id` requires `expected_revision`), and `deprecate` obsolete entries."
                }
            }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "tools": mcp_tools_schema() }
            }),
            "tools/call" => {
                let params = msg.get("params").unwrap_or(&Value::Null);
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let args = params.get("arguments").unwrap_or(&Value::Null);
                match handle_mcp_tool_call(&client, &paths, &mut idempotency, name, args) {
                    Ok(val) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{ "type": "text", "text": serde_json::to_string_pretty(&val)? }],
                            "structuredContent": val,
                            "isError": false
                        }
                    }),
                    Err(err) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{ "type": "text", "text": err.to_string() }],
                            "isError": true
                        }
                    }),
                }
            }
            _ => json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("Method not found: {method}") }
            }),
        };
        writeln!(stdout, "{}", serde_json::to_string(&response)?)?;
        stdout.flush()?;
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use serde_json::Map;
    use std::cell::RefCell;

    #[derive(Default)]
    struct MockState {
        next_id: usize,
        collections: Vec<Value>,
        docs: Vec<Value>,
    }

    pub struct MockOutlineBackend {
        base: String,
        state: RefCell<MockState>,
    }

    impl MockOutlineBackend {
        pub fn new() -> Self {
            Self {
                base: "https://outline.test.ts.net".into(),
                state: RefCell::new(MockState::default()),
            }
        }

        pub fn seed_doc(&self, project: &str, title: &str, text: &str, published: bool) -> String {
            let col_id = self.ensure_collection(project).unwrap();
            let mut st = self.state.borrow_mut();
            st.next_id += 1;
            let doc_id = format!("doc-{}", st.next_id);
            let doc = json!({
                "id": doc_id,
                "collectionId": col_id,
                "title": title,
                "text": text,
                "url": format!("/doc/{doc_id}"),
                "updatedAt": "2026-12-01T00:00:00Z",
                "publishedAt": if published { json!("2026-12-01T00:00:00Z") } else { Value::Null },
            });
            st.docs.push(doc);
            doc_id
        }
    }

    impl OutlineBackend for MockOutlineBackend {
        fn base_url(&self) -> &str {
            &self.base
        }

        fn rpc(&self, method: &str, payload: &Value) -> Result<Value> {
            let mut st = self.state.borrow_mut();
            match method {
                "collections.list" => Ok(json!({ "ok": true, "data": st.collections })),
                "collections.create" => {
                    st.next_id += 1;
                    let id = format!("col-{}", st.next_id);
                    let col = json!({
                        "id": id,
                        "name": payload["name"].as_str().unwrap_or("global"),
                    });
                    st.collections.push(col.clone());
                    Ok(json!({ "ok": true, "data": col }))
                }
                "documents.list" => {
                    let cid = payload.get("collectionId").and_then(Value::as_str);
                    let filtered: Vec<Value> = st
                        .docs
                        .iter()
                        .filter(|d| {
                            cid.is_none_or(|c| {
                                d.get("collectionId").and_then(Value::as_str) == Some(c)
                            })
                        })
                        .cloned()
                        .collect();
                    Ok(json!({ "ok": true, "data": filtered }))
                }
                "documents.drafts" => {
                    let drafts: Vec<Value> = st
                        .docs
                        .iter()
                        .filter(|d| d.get("publishedAt").is_some_and(Value::is_null))
                        .cloned()
                        .collect();
                    Ok(json!({ "ok": true, "data": drafts }))
                }
                "documents.info" => {
                    let id = payload.get("id").and_then(Value::as_str).unwrap_or("");
                    if let Some(doc) = st
                        .docs
                        .iter()
                        .find(|d| d.get("id").and_then(Value::as_str) == Some(id))
                    {
                        Ok(json!({ "ok": true, "data": doc.clone() }))
                    } else {
                        Err(SetupError::Http(format!("doc {id} not found")))
                    }
                }
                "documents.search" => {
                    // Simulate Outline's weak CJK search: only matches ASCII tokens on published docs.
                    let q = payload
                        .get("query")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_ascii_lowercase();
                    let cid = payload.get("collectionId").and_then(Value::as_str);
                    let mut out = Vec::new();
                    if q.is_ascii() {
                        for doc in &st.docs {
                            if doc.get("publishedAt").is_some_and(Value::is_null) {
                                continue;
                            }
                            if let Some(c) = cid
                                && doc.get("collectionId").and_then(Value::as_str) != Some(c)
                            {
                                continue;
                            }
                            let hay = format!(
                                "{} {}",
                                doc.get("title").and_then(Value::as_str).unwrap_or(""),
                                doc.get("text").and_then(Value::as_str).unwrap_or("")
                            )
                            .to_ascii_lowercase();
                            if hay.contains(&q) {
                                out.push(json!({ "document": doc.clone(), "context": q }));
                            }
                        }
                    }
                    Ok(json!({ "ok": true, "data": out }))
                }
                "documents.create" => {
                    st.next_id += 1;
                    let doc_id = format!("doc-{}", st.next_id);
                    let publish = payload
                        .get("publish")
                        .and_then(Value::as_bool)
                        .unwrap_or(true);
                    let doc = json!({
                        "id": doc_id,
                        "collectionId": payload["collectionId"],
                        "title": payload["title"],
                        "text": payload["text"],
                        "url": format!("/doc/{doc_id}"),
                        "updatedAt": utc_now_iso8601(),
                        "publishedAt": if publish { json!(utc_now_iso8601()) } else { Value::Null },
                    });
                    st.docs.push(doc.clone());
                    Ok(json!({ "ok": true, "data": doc }))
                }
                "documents.update" => {
                    let id = payload.get("id").and_then(Value::as_str).unwrap_or("");
                    let publish = payload
                        .get("publish")
                        .and_then(Value::as_bool)
                        .unwrap_or(true);
                    for doc in &mut st.docs {
                        if doc.get("id").and_then(Value::as_str) == Some(id) {
                            doc["title"] = payload["title"].clone();
                            doc["text"] = payload["text"].clone();
                            if let Some(c) = payload.get("collectionId")
                                && !c.as_str().unwrap_or("").is_empty()
                            {
                                doc["collectionId"] = c.clone();
                            }
                            doc["updatedAt"] = json!(utc_now_iso8601());
                            doc["publishedAt"] = if publish {
                                json!(utc_now_iso8601())
                            } else {
                                Value::Null
                            };
                            return Ok(json!({ "ok": true, "data": doc.clone() }));
                        }
                    }
                    Err(SetupError::Http(format!("doc {id} not found")))
                }
                other => Err(SetupError::Http(format!("unsupported mock method {other}"))),
            }
        }

        fn paginate(&self, method: &str, extra: Option<&Map<String, Value>>) -> Result<Vec<Value>> {
            let payload = Value::Object(extra.cloned().unwrap_or_default());
            let resp = self.rpc(method, &payload)?;
            Ok(resp
                .get("data")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{test_support::MockOutlineBackend, *};

    fn test_paths(dir: &Path) -> McpRuntimePaths {
        McpRuntimePaths {
            index_cache: dir.join("knowledge-index.json"),
            idempotency_store: dir.join("knowledge-idempotency.json"),
        }
    }

    #[test]
    fn v2_mcp_end_to_end_submit_read_cas_duplicate_supersede_deprecate_and_cjk_search() {
        let dir = tempfile::tempdir().unwrap();
        let paths = test_paths(dir.path());
        let backend = MockOutlineBackend::new();
        let mut idem = IdempotencyStore::load(paths.idempotency_store.clone());

        // 1. Submit verified v2 entry (default status = verified, real UTC updated_at, no `git` key)
        let created = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem,
            "submit",
            &json!({
                "entry": {
                    "idempotency_key": "idem-create-1",
                    "project": "kite",
                    "title": "Sunshine 音频采集与 PulseAudio 规避",
                    "kind": "pitfall",
                    "trigger": "排查 Linux 桌面音频崩溃或无声时",
                    "summary": "保持 stream_audio = enabled，不切换宿主默认 sink",
                    "body": "## 根因\n切换默认 sink 会触发 PulseAudio abort。",
                    "author": "codex@wen-mac",
                    "tags": ["sunshine", "音频"],
                    "sources": ["docs/backend-setup.md"],
                    "code_refs": ["crates/kite-stream/src/lib.rs"]
                }
            }),
        )
        .unwrap();
        assert_eq!(created["entry"]["status"], "verified");
        assert_eq!(created["entry"]["kind"], "pitfall");
        assert!(
            created["entry"]["updated_at"]
                .as_str()
                .unwrap()
                .ends_with('Z')
        );
        assert!(created.get("git").is_none());
        let entry_id = created["entry"]["id"].as_str().unwrap().to_string();
        let rev1 = created["revision"].as_str().unwrap().to_string();

        // 2. Persistent idempotency survives fresh store reload
        let mut idem_reloaded = IdempotencyStore::load(paths.idempotency_store.clone());
        let replay = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "submit",
            &json!({
                "entry": {
                    "idempotency_key": "idem-create-1",
                    "project": "kite",
                    "title": "Sunshine 音频采集与 PulseAudio 规避",
                    "kind": "pitfall",
                    "trigger": "排查 Linux 桌面音频崩溃或无声时",
                    "summary": "保持 stream_audio = enabled，不切换宿主默认 sink",
                    "body": "## 根因\n切换默认 sink 会触发 PulseAudio abort。",
                    "author": "codex@wen-mac",
                    "sources": ["docs/backend-setup.md"]
                }
            }),
        )
        .unwrap();
        assert_eq!(replay["entry"]["id"], entry_id);

        // 3. Read separates structured metadata and clean headerless body
        let read_res = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "read",
            &json!({ "id": entry_id }),
        )
        .unwrap();
        assert_eq!(read_res["metadata"]["kind"], "pitfall");
        assert_eq!(read_res["metadata"]["legacy"], false);
        assert_eq!(
            read_res["body"],
            "## 根因\n切换默认 sink 会触发 PulseAudio abort。"
        );
        assert!(
            !read_res["body"]
                .as_str()
                .unwrap()
                .contains("Knowledge Metadata")
        );

        // 4. Updating existing id WITHOUT expected_revision MUST fail
        let missing_cas = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "submit",
            &json!({
                "entry": {
                    "id": entry_id,
                    "idempotency_key": "idem-update-no-cas",
                    "project": "kite",
                    "title": "Sunshine 音频采集与 PulseAudio 规避",
                    "kind": "pitfall",
                    "trigger": "排查 Linux 桌面音频崩溃或无声时",
                    "summary": "更新摘要",
                    "body": "新正文",
                    "author": "codex@wen-mac",
                    "sources": ["docs/backend-setup.md"]
                }
            }),
        );
        assert!(missing_cas.is_err());

        // 5. Updating with matching expected_revision succeeds
        let updated = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "submit",
            &json!({
                "entry": {
                    "id": entry_id,
                    "expected_revision": rev1,
                    "idempotency_key": "idem-update-cas-ok",
                    "project": "kite",
                    "title": "Sunshine 音频采集与 PulseAudio 规避",
                    "kind": "pitfall",
                    "trigger": "排查 Linux 桌面音频崩溃或无声时",
                    "summary": "保持 stream_audio = enabled，避免 PulseAudio abort",
                    "body": "## 根因\n保持默认 sink。\n",
                    "author": "codex@wen-mac",
                    "tags": ["sunshine", "音频"],
                    "sources": ["docs/backend-setup.md"]
                }
            }),
        )
        .unwrap();
        let rev2 = updated["revision"].as_str().unwrap().to_string();
        assert_ne!(rev1, rev2);

        // 6. CJK search hits via local index even when mock Outline remote search returns empty for CJK
        let cjk = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "search",
            &json!({ "query": "音频采集", "project": "kite" }),
        )
        .unwrap();
        assert_eq!(cjk["results"].as_array().unwrap().len(), 1);
        assert_eq!(cjk["results"][0]["id"], entry_id);
        assert_eq!(cjk["results"][0]["status"], "verified");
        assert_eq!(cjk["results"][0]["kind"], "pitfall");
        assert_eq!(cjk["results"][0]["match_source"], "local");

        // 7. list_index returns compact entries
        let idx = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "list_index",
            &json!({ "project": "kite" }),
        )
        .unwrap();
        assert_eq!(idx["total"], 1);
        assert_eq!(idx["entries"][0]["id"], entry_id);

        // 8. Pre-write duplicate guard rejects near-duplicate creation without force_new/supersedes
        let dup_err = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "submit",
            &json!({
                "entry": {
                    "idempotency_key": "idem-dup-1",
                    "project": "kite",
                    "title": "Sunshine 音频采集与 PulseAudio 规避指南",
                    "kind": "pitfall",
                    "trigger": "排查 Linux 桌面音频崩溃或无声",
                    "summary": "保持 stream_audio = enabled，避免 PulseAudio abort",
                    "body": "重复内容",
                    "author": "agy@wen-mac",
                    "tags": ["sunshine", "音频"],
                    "sources": ["docs/backend-setup.md"]
                }
            }),
        );
        assert!(dup_err.is_err());
        assert!(
            dup_err
                .unwrap_err()
                .to_string()
                .contains("duplicate_candidate")
        );

        // 9. Submitting with `supersedes` succeeds and auto-deprecates the old entry
        let replacement = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "submit",
            &json!({
                "entry": {
                    "idempotency_key": "idem-supersede-1",
                    "project": "kite",
                    "title": "Sunshine 音频采集 v2 规范",
                    "kind": "decision",
                    "trigger": "配置 Sunshine 音频与 PulseAudio 时",
                    "summary": "新版规范替代旧踩坑条目",
                    "body": "完整新版结论。",
                    "author": "agy@wen-mac",
                    "sources": ["rfcs/0016-desktop-audio.md"],
                    "supersedes": [entry_id]
                }
            }),
        )
        .unwrap();
        let new_id = replacement["entry"]["id"].as_str().unwrap().to_string();
        assert_eq!(replacement["superseded"], json!([entry_id]));

        let old_after = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "read",
            &json!({ "id": entry_id }),
        )
        .unwrap();
        assert_eq!(old_after["metadata"]["status"], "deprecated");
        assert_eq!(old_after["metadata"]["superseded_by"], new_id);
        assert!(
            old_after["metadata"]["summary"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED]")
        );
        assert!(
            old_after["metadata"]["trigger"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED - Historical only]")
        );
        assert!(
            old_after["body"]
                .as_str()
                .unwrap()
                .contains("## Historical Content (Deprecated — Reference Only)")
        );
        assert!(
            old_after["title"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED]")
        );

        // 10. Explicit `deprecate` tool enforces CAS and marks new_id deprecated
        let new_rev = replacement["revision"].as_str().unwrap().to_string();
        let bad_dep = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "deprecate",
            &json!({
                "id": new_id,
                "expected_revision": "wrong-rev",
                "reason": "no longer needed",
                "author": "codex@wen-mac"
            }),
        );
        assert!(bad_dep.is_err());

        let dep_ok = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "deprecate",
            &json!({
                "id": new_id,
                "expected_revision": new_rev,
                "reason": "replaced by PipeWire pipeline",
                "author": "codex@wen-mac"
            }),
        )
        .unwrap();
        assert_eq!(dep_ok["entry"]["status"], "deprecated");
        assert!(
            dep_ok["entry"]["title"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED]")
        );

        let dep_after = handle_mcp_tool_call(
            &backend,
            &paths,
            &mut idem_reloaded,
            "read",
            &json!({ "id": new_id }),
        )
        .unwrap();
        assert_eq!(dep_after["metadata"]["status"], "deprecated");
        assert!(
            dep_after["metadata"]["summary"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED] replaced by PipeWire pipeline")
        );
        assert!(
            dep_after["metadata"]["trigger"]
                .as_str()
                .unwrap()
                .starts_with("[DEPRECATED - Historical only]")
        );
        assert!(
            dep_after["body"]
                .as_str()
                .unwrap()
                .contains("## Historical Content (Deprecated — Reference Only)")
        );
    }
}
