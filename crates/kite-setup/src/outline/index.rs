use super::{
    OutlineBackend,
    schema::{parse_outline_markdown, unix_now_secs, utc_now_iso8601},
};
use crate::{Result, atomic_write, sha256_hex, user_home};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::{
    collections::{HashMap, HashSet},
    env, fs,
    path::{Path, PathBuf},
};

pub const INDEX_CACHE_VERSION: u32 = 2;
pub const DEFAULT_INDEX_TTL_SECS: i64 = 300;
const BODY_PREVIEW_MAX_BYTES: usize = 4096;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KnowledgeIndexCache {
    pub version: u32,
    pub synced_at: String,
    pub synced_unix: i64,
    pub base_url: String,
    pub entries: Vec<IndexedKnowledgeEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexedKnowledgeEntry {
    pub id: String,
    pub outline_id: String,
    pub project: String,
    pub title: String,
    pub kind: Option<String>,
    pub status: String,
    pub author: String,
    pub tags: Vec<String>,
    pub updated_at: String,
    pub trigger: String,
    pub summary: String,
    pub sources: Vec<String>,
    pub code_refs: Vec<String>,
    pub supersedes: Vec<String>,
    pub superseded_by: Option<String>,
    pub legacy: bool,
    pub revision: String,
    pub url: String,
    pub body_preview: String,
}

#[derive(Debug, Clone)]
pub struct LocalSearchHit {
    pub entry: IndexedKnowledgeEntry,
    pub score: f64,
    pub snippet: String,
}

#[derive(Debug, Clone)]
pub struct RemoteSearchHit {
    pub id: String,
    pub outline_id: String,
    pub title: String,
    pub project: String,
    pub kind: Option<String>,
    pub status: String,
    pub author: String,
    pub tags: Vec<String>,
    pub updated_at: String,
    pub trigger: String,
    pub summary: String,
    pub code_refs: Vec<String>,
    pub revision: String,
    pub snippet: String,
    pub url: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct HybridSearchHit {
    pub id: String,
    pub outline_id: String,
    pub title: String,
    pub project: String,
    pub kind: Option<String>,
    pub status: String,
    pub author: String,
    pub tags: Vec<String>,
    pub updated_at: String,
    pub trigger: String,
    pub summary: String,
    pub code_refs: Vec<String>,
    pub revision: String,
    pub score: f64,
    pub match_source: String,
    pub snippet: String,
    pub url: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct SimilarCandidate {
    pub id: String,
    pub outline_id: String,
    pub title: String,
    pub kind: Option<String>,
    pub status: String,
    pub trigger: String,
    pub summary: String,
    pub similarity: f64,
}

pub fn default_index_cache_path() -> Result<PathBuf> {
    if let Ok(override_path) = env::var("KITE_KNOWLEDGE_INDEX_PATH")
        && !override_path.trim().is_empty()
    {
        return Ok(PathBuf::from(override_path.trim()));
    }
    Ok(user_home()?.join(".cache/kite/knowledge-index.json"))
}

fn truncate_utf8(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

pub fn doc_to_indexed_entry(
    doc: &Value,
    col_id_to_name: &HashMap<String, String>,
    base_url: &str,
) -> IndexedKnowledgeEntry {
    let doc_id = doc
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let title = doc
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let raw_text = doc.get("text").and_then(Value::as_str).unwrap_or("");
    let cid = doc
        .get("collectionId")
        .and_then(Value::as_str)
        .unwrap_or("");
    let project_from_col = col_id_to_name
        .get(cid)
        .cloned()
        .unwrap_or_else(|| "global".to_string());
    let doc_updated = doc.get("updatedAt").and_then(Value::as_str).unwrap_or("");
    let parsed = parse_outline_markdown(raw_text, &doc_id, &project_from_col, &title, doc_updated);

    let mut status = parsed.metadata.status;
    // Outline drafts have publishedAt == null; preserve explicit deprecated over draft.
    if status != "deprecated"
        && doc.get("publishedAt").is_some_and(Value::is_null)
        && parsed.metadata.legacy
    {
        status = "draft".to_string();
    }

    let url_path = doc.get("url").and_then(Value::as_str).unwrap_or("");
    let full_url = if url_path.starts_with("http://") || url_path.starts_with("https://") {
        url_path.to_string()
    } else {
        format!("{}{}", base_url.trim_end_matches('/'), url_path)
    };

    IndexedKnowledgeEntry {
        id: parsed.metadata.id,
        outline_id: doc_id,
        project: project_from_col,
        title,
        kind: parsed.metadata.kind,
        status,
        author: parsed.metadata.author,
        tags: parsed.metadata.tags,
        updated_at: parsed.metadata.updated_at,
        trigger: parsed.metadata.trigger,
        summary: parsed.metadata.summary,
        sources: parsed.metadata.sources,
        code_refs: parsed.metadata.code_refs,
        supersedes: parsed.metadata.supersedes,
        superseded_by: parsed.metadata.superseded_by,
        legacy: parsed.metadata.legacy,
        revision: sha256_hex(raw_text.as_bytes()),
        url: full_url,
        body_preview: truncate_utf8(&parsed.body, BODY_PREVIEW_MAX_BYTES),
    }
}

pub fn load_cache(cache_path: &Path) -> Option<KnowledgeIndexCache> {
    let raw = fs::read_to_string(cache_path).ok()?;
    let cache: KnowledgeIndexCache = serde_json::from_str(&raw).ok()?;
    if cache.version != INDEX_CACHE_VERSION {
        return None;
    }
    Some(cache)
}

pub fn save_cache(cache_path: &Path, cache: &KnowledgeIndexCache) -> Result<()> {
    let bytes = format!("{}\n", serde_json::to_string_pretty(cache)?);
    atomic_write(cache_path, bytes.as_bytes(), 0o600)
}

pub(crate) fn sync_index_from_backend(
    backend: &dyn OutlineBackend,
    cache_path: &Path,
) -> Result<KnowledgeIndexCache> {
    let cols = backend.paginate("collections.list", None)?;
    let col_id_to_name: HashMap<String, String> = cols
        .iter()
        .filter_map(|c| {
            Some((
                c.get("id")?.as_str()?.to_string(),
                c.get("name")?.as_str()?.to_string(),
            ))
        })
        .collect();

    let mut seen_outline_ids: HashSet<String> = HashSet::new();
    let mut entries: Vec<IndexedKnowledgeEntry> = Vec::new();

    for col in &cols {
        let Some(col_id) = col.get("id").and_then(Value::as_str) else {
            continue;
        };
        let mut filter = Map::new();
        filter.insert("collectionId".into(), json!(col_id));
        filter.insert("statusFilter".into(), json!(["published", "draft"]));
        let docs = backend.paginate("documents.list", Some(&filter))?;
        for doc in docs {
            let Some(doc_id) = doc.get("id").and_then(Value::as_str) else {
                continue;
            };
            if !seen_outline_ids.insert(doc_id.to_string()) {
                continue;
            }
            entries.push(doc_to_indexed_entry(
                &doc,
                &col_id_to_name,
                backend.base_url(),
            ));
        }
    }

    if let Ok(drafts) = backend.paginate("documents.drafts", None) {
        for doc in drafts {
            let Some(doc_id) = doc.get("id").and_then(Value::as_str) else {
                continue;
            };
            if !seen_outline_ids.insert(doc_id.to_string()) {
                continue;
            }
            entries.push(doc_to_indexed_entry(
                &doc,
                &col_id_to_name,
                backend.base_url(),
            ));
        }
    }

    entries.sort_by(|a, b| {
        b.updated_at
            .cmp(&a.updated_at)
            .then_with(|| a.id.cmp(&b.id))
    });

    let cache = KnowledgeIndexCache {
        version: INDEX_CACHE_VERSION,
        synced_at: utc_now_iso8601(),
        synced_unix: unix_now_secs(),
        base_url: backend.base_url().to_string(),
        entries,
    };
    save_cache(cache_path, &cache)?;
    Ok(cache)
}

pub(crate) fn load_or_sync_index(
    backend: &dyn OutlineBackend,
    cache_path: &Path,
    max_age_secs: i64,
    force_refresh: bool,
) -> Result<KnowledgeIndexCache> {
    if !force_refresh
        && let Some(cached) = load_cache(cache_path)
        && cached.base_url == backend.base_url()
        && unix_now_secs().saturating_sub(cached.synced_unix) <= max_age_secs
    {
        return Ok(cached);
    }
    sync_index_from_backend(backend, cache_path)
}

pub fn upsert_cache_entry(cache_path: &Path, base_url: &str, entry: IndexedKnowledgeEntry) {
    let mut cache = load_cache(cache_path)
        .filter(|c| c.base_url == base_url)
        .unwrap_or_else(|| KnowledgeIndexCache {
            version: INDEX_CACHE_VERSION,
            synced_at: utc_now_iso8601(),
            synced_unix: unix_now_secs(),
            base_url: base_url.to_string(),
            entries: Vec::new(),
        });
    if let Some(existing) = cache
        .entries
        .iter_mut()
        .find(|e| e.outline_id == entry.outline_id || e.id == entry.id)
    {
        *existing = entry;
    } else {
        cache.entries.push(entry);
    }
    cache.entries.sort_by(|a, b| {
        b.updated_at
            .cmp(&a.updated_at)
            .then_with(|| a.id.cmp(&b.id))
    });
    cache.synced_at = utc_now_iso8601();
    cache.synced_unix = unix_now_secs();
    let _ = save_cache(cache_path, &cache);
}

fn is_cjk(c: char) -> bool {
    matches!(
        c as u32,
        0x4E00..=0x9FFF
            | 0x3400..=0x4DBF
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
            | 0xAC00..=0xD7AF
    )
}

/// Pure-Rust CJK bigram + Latin/ASCII token extractor.
/// Emits overlapping 2-char bigrams for CJK runs (and single chars for len-1 CJK runs)
/// plus lowercased Latin/digit words and sub-tokens split on `_`, `-`, `/`, `.`, `:`.
pub fn tokenize(text: &str) -> Vec<String> {
    let mut tokens: Vec<String> = Vec::new();
    let mut ascii_buf = String::new();
    let mut cjk_buf: Vec<char> = Vec::new();

    let flush_ascii = |buf: &mut String, out: &mut Vec<String>| {
        if buf.is_empty() {
            return;
        }
        let lower = buf.to_ascii_lowercase();
        let trimmed = lower.trim_matches(|c: char| matches!(c, '_' | '-' | '/' | '.' | ':'));
        if !trimmed.is_empty() {
            out.push(trimmed.to_string());
            if trimmed.contains(['_', '-', '/', '.', ':']) {
                for part in trimmed.split(['_', '-', '/', '.', ':']) {
                    if !part.is_empty() && part != trimmed {
                        out.push(part.to_string());
                    }
                }
            }
        }
        buf.clear();
    };

    let flush_cjk = |buf: &mut Vec<char>, out: &mut Vec<String>| {
        if buf.is_empty() {
            return;
        }
        if buf.len() == 1 {
            out.push(buf[0].to_string());
        } else {
            for w in buf.windows(2) {
                let mut bg = String::with_capacity(6);
                bg.push(w[0]);
                bg.push(w[1]);
                out.push(bg);
            }
        }
        buf.clear();
    };

    for ch in text.chars() {
        if is_cjk(ch) {
            flush_ascii(&mut ascii_buf, &mut tokens);
            cjk_buf.push(ch);
        } else if ch.is_ascii_alphanumeric() || matches!(ch, '_' | '-' | '/' | '.' | ':') {
            flush_cjk(&mut cjk_buf, &mut tokens);
            ascii_buf.push(ch);
        } else {
            flush_ascii(&mut ascii_buf, &mut tokens);
            flush_cjk(&mut cjk_buf, &mut tokens);
        }
    }
    flush_ascii(&mut ascii_buf, &mut tokens);
    flush_cjk(&mut cjk_buf, &mut tokens);
    tokens
}

pub fn matches_filters(
    entry: &IndexedKnowledgeEntry,
    project: Option<&str>,
    kind: Option<&str>,
    status_filter: &str,
    include_deprecated: bool,
) -> bool {
    if let Some(proj) = project.filter(|s| !s.trim().is_empty())
        && !entry.project.trim().eq_ignore_ascii_case(proj.trim())
    {
        return false;
    }
    if let Some(k) = kind.filter(|s| !s.trim().is_empty()) {
        let Some(ref ek) = entry.kind else {
            return false;
        };
        if !ek.eq_ignore_ascii_case(k.trim()) {
            return false;
        }
    }
    let sf = status_filter.trim().to_ascii_lowercase();
    match sf.as_str() {
        "all" => {
            if !include_deprecated && entry.status == "deprecated" {
                return false;
            }
        }
        "deprecated" => {
            if entry.status != "deprecated" {
                return false;
            }
        }
        "draft" => {
            if entry.status != "draft" {
                return false;
            }
        }
        _ => {
            // Default: "verified" (and deprecated if explicitly requested)
            if entry.status == "deprecated" {
                if !include_deprecated {
                    return false;
                }
            } else if entry.status != "verified" {
                return false;
            }
        }
    }
    true
}

fn build_snippet(entry: &IndexedKnowledgeEntry, query: &str) -> String {
    if !entry.summary.trim().is_empty() {
        return entry.summary.clone();
    }
    let q = query.trim().to_ascii_lowercase();
    let body = entry.body_preview.trim();
    if !q.is_empty()
        && let Some(pos) = body.to_ascii_lowercase().find(&q)
    {
        let start = body[..pos]
            .char_indices()
            .rev()
            .nth(40)
            .map(|(i, _)| i)
            .unwrap_or(0);
        let end = body[pos..]
            .char_indices()
            .nth(140)
            .map(|(i, _)| pos + i)
            .unwrap_or(body.len());
        return body[start..end].replace('\n', " ").trim().to_string();
    }
    truncate_utf8(body, 180).replace('\n', " ")
}

/// Field-weighted BM25 + exact substring boost over the local CJK+Latin index.
pub fn search_local_index(
    cache: &KnowledgeIndexCache,
    query: &str,
    project: Option<&str>,
    kind: Option<&str>,
    status_filter: &str,
    include_deprecated: bool,
    limit: usize,
) -> Vec<LocalSearchHit> {
    let candidates: Vec<&IndexedKnowledgeEntry> = cache
        .entries
        .iter()
        .filter(|e| matches_filters(e, project, kind, status_filter, include_deprecated))
        .collect();
    if candidates.is_empty() {
        return Vec::new();
    }

    let q_tokens: Vec<String> = {
        let mut seen = HashSet::new();
        tokenize(query)
            .into_iter()
            .filter(|t| seen.insert(t.clone()))
            .collect()
    };
    let q_lower = query.trim().to_ascii_lowercase();

    // Precompute weighted term frequencies per doc and document frequencies.
    let mut doc_tf: Vec<(HashMap<String, f64>, f64)> = Vec::with_capacity(candidates.len());
    let mut df: HashMap<String, usize> = HashMap::new();
    let mut total_len = 0.0f64;

    for entry in &candidates {
        let mut tf: HashMap<String, f64> = HashMap::new();
        let fields: [(&str, f64); 5] = [
            (&entry.title, 3.0),
            (&entry.trigger, 2.5),
            (&entry.summary, 2.0),
            (&entry.body_preview, 1.0),
            (&entry.code_refs.join(" "), 1.5),
        ];
        let mut doc_len = 0.0f64;
        for (text, weight) in fields {
            for tok in tokenize(text) {
                *tf.entry(tok).or_insert(0.0) += weight;
                doc_len += 1.0;
            }
        }
        for tag in &entry.tags {
            for tok in tokenize(tag) {
                *tf.entry(tok).or_insert(0.0) += 2.5;
                doc_len += 1.0;
            }
        }
        for tok in tf.keys() {
            *df.entry(tok.clone()).or_insert(0) += 1;
        }
        total_len += doc_len.max(1.0);
        doc_tf.push((tf, doc_len.max(1.0)));
    }

    let n = candidates.len() as f64;
    let avg_dl = (total_len / n).max(1.0);
    let k1 = 1.5f64;
    let b = 0.75f64;

    let mut hits: Vec<LocalSearchHit> = Vec::new();
    for (idx, entry) in candidates.iter().enumerate() {
        let (ref tf, dl) = doc_tf[idx];
        let mut score = 0.0f64;
        for qt in &q_tokens {
            if let Some(&f) = tf.get(qt) {
                let doc_freq = *df.get(qt).unwrap_or(&0) as f64;
                let idf = ((n - doc_freq + 0.5) / (doc_freq + 0.5) + 1.0).ln();
                score += idf * ((f * (k1 + 1.0)) / (f + k1 * (1.0 - b + b * dl / avg_dl)));
            }
        }

        // Exact substring boost (critical for Chinese phrases & exact symbol queries).
        if q_lower.chars().count() >= 2 {
            if entry.title.to_ascii_lowercase().contains(&q_lower) {
                score += 6.0;
            }
            if entry.trigger.to_ascii_lowercase().contains(&q_lower)
                || entry.summary.to_ascii_lowercase().contains(&q_lower)
            {
                score += 4.0;
            }
            if entry.body_preview.to_ascii_lowercase().contains(&q_lower)
                || entry
                    .tags
                    .iter()
                    .any(|t| t.to_ascii_lowercase().contains(&q_lower))
            {
                score += 2.0;
            }
        }

        if score > 0.0 {
            hits.push(LocalSearchHit {
                entry: (*entry).clone(),
                score,
                snippet: build_snippet(entry, query),
            });
        }
    }

    hits.sort_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| b.entry.updated_at.cmp(&a.entry.updated_at))
    });
    hits.truncate(limit);
    hits
}

/// Reciprocal Rank Fusion combining Outline remote search + local CJK BM25 hits.
pub fn fuse_hybrid_results(
    remote: Vec<RemoteSearchHit>,
    local: Vec<LocalSearchHit>,
    limit: usize,
) -> Vec<HybridSearchHit> {
    const K: f64 = 60.0;
    let mut fused: HashMap<String, HybridSearchHit> = HashMap::new();

    for (rank, hit) in local.into_iter().enumerate() {
        let rrf = 1.0 / (K + (rank + 1) as f64);
        fused.insert(
            hit.entry.id.clone(),
            HybridSearchHit {
                id: hit.entry.id,
                outline_id: hit.entry.outline_id,
                title: hit.entry.title,
                project: hit.entry.project,
                kind: hit.entry.kind,
                status: hit.entry.status,
                author: hit.entry.author,
                tags: hit.entry.tags,
                updated_at: hit.entry.updated_at,
                trigger: hit.entry.trigger,
                summary: hit.entry.summary,
                code_refs: hit.entry.code_refs,
                revision: hit.entry.revision,
                score: rrf,
                match_source: "local".to_string(),
                snippet: hit.snippet,
                url: hit.entry.url,
            },
        );
    }

    for (rank, hit) in remote.into_iter().enumerate() {
        let rrf = 1.0 / (K + (rank + 1) as f64);
        if let Some(existing) = fused.get_mut(&hit.id) {
            existing.score += rrf;
            existing.match_source = "hybrid".to_string();
            if existing.snippet.is_empty() && !hit.snippet.is_empty() {
                existing.snippet = hit.snippet;
            }
        } else {
            fused.insert(
                hit.id.clone(),
                HybridSearchHit {
                    id: hit.id,
                    outline_id: hit.outline_id,
                    title: hit.title,
                    project: hit.project,
                    kind: hit.kind,
                    status: hit.status,
                    author: hit.author,
                    tags: hit.tags,
                    updated_at: hit.updated_at,
                    trigger: hit.trigger,
                    summary: hit.summary,
                    code_refs: hit.code_refs,
                    revision: hit.revision,
                    score: rrf,
                    match_source: "remote".to_string(),
                    snippet: hit.snippet,
                    url: hit.url,
                },
            );
        }
    }

    let mut rows: Vec<HybridSearchHit> = fused.into_values().collect();
    rows.sort_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| b.updated_at.cmp(&a.updated_at))
    });
    rows.truncate(limit);
    rows
}

fn normalized_title(s: &str) -> String {
    s.trim()
        .strip_prefix("[DEPRECATED]")
        .unwrap_or(s.trim())
        .trim()
        .to_ascii_lowercase()
}

fn token_set(parts: &[&str]) -> HashSet<String> {
    let mut set = HashSet::new();
    for p in parts {
        for tok in tokenize(p) {
            set.insert(tok);
        }
    }
    set
}

fn jaccard(a: &HashSet<String>, b: &HashSet<String>) -> f64 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let inter = a.intersection(b).count() as f64;
    let union = a.union(b).count() as f64;
    if union == 0.0 { 0.0 } else { inter / union }
}

fn dice(a: &HashSet<String>, b: &HashSet<String>) -> f64 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let inter = a.intersection(b).count();
    if inter < 2 {
        return 0.0;
    }
    (2.0 * inter as f64) / ((a.len() + b.len()) as f64)
}

pub fn entry_similarity(
    a_title: &str,
    a_trigger: &str,
    a_summary: &str,
    a_tags: &[String],
    b: &IndexedKnowledgeEntry,
) -> f64 {
    let na = normalized_title(a_title);
    let nb = normalized_title(&b.title);
    if !na.is_empty() && na == nb {
        return 1.0;
    }
    let a_tags_str = a_tags.join(" ");
    let b_tags_str = b.tags.join(" ");
    let title_a = token_set(&[a_title]);
    let title_b = token_set(&[&b.title]);
    let title_sim = jaccard(&title_a, &title_b).max(dice(&title_a, &title_b));
    let full_a = token_set(&[a_title, a_trigger, a_summary, &a_tags_str]);
    let full_b = token_set(&[&b.title, &b.trigger, &b.summary, &b_tags_str]);
    let full_sim = jaccard(&full_a, &full_b);
    title_sim.max(full_sim)
}

pub const DUPLICATE_SIMILARITY_THRESHOLD: f64 = 0.42;

#[allow(clippy::too_many_arguments)]
pub fn find_similar_candidates(
    cache: &KnowledgeIndexCache,
    project: &str,
    title: &str,
    trigger: &str,
    summary: &str,
    tags: &[String],
    _body: &str,
    exclude_id: Option<&str>,
) -> Vec<SimilarCandidate> {
    let mut out = Vec::new();
    for entry in &cache.entries {
        if entry.status == "deprecated" {
            continue;
        }
        if !entry.project.trim().eq_ignore_ascii_case(project.trim()) {
            continue;
        }
        if let Some(ex) = exclude_id
            && (entry.id == ex || entry.outline_id == ex)
        {
            continue;
        }
        // Skip synthetic per-project index docs
        if entry.id.starts_with("index-") {
            continue;
        }
        let sim = entry_similarity(title, trigger, summary, tags, entry);
        if sim >= DUPLICATE_SIMILARITY_THRESHOLD {
            out.push(SimilarCandidate {
                id: entry.id.clone(),
                outline_id: entry.outline_id.clone(),
                title: entry.title.clone(),
                kind: entry.kind.clone(),
                status: entry.status.clone(),
                trigger: entry.trigger.clone(),
                summary: entry.summary.clone(),
                similarity: (sim * 1000.0).round() / 1000.0,
            });
        }
    }
    out.sort_by(|a, b| b.similarity.total_cmp(&a.similarity));
    out.truncate(3);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_cache() -> KnowledgeIndexCache {
        KnowledgeIndexCache {
            version: INDEX_CACHE_VERSION,
            synced_at: "2026-12-07T12:00:00Z".into(),
            synced_unix: 1_796_644_800,
            base_url: "https://outline.example.ts.net".into(),
            entries: vec![
                IndexedKnowledgeEntry {
                    id: "k-audio".into(),
                    outline_id: "doc-1".into(),
                    project: "kite".into(),
                    title: "Sunshine 音频采集与 PulseAudio 崩溃规避".into(),
                    kind: Some("pitfall".into()),
                    status: "verified".into(),
                    author: "codex@wen-mac".into(),
                    tags: vec!["sunshine".into(), "pulseaudio".into(), "音频".into()],
                    updated_at: "2026-12-06T10:00:00Z".into(),
                    trigger: "排查桌面音频无声或 PulseAudio abort 时".into(),
                    summary: "保持 stream_audio = enabled，不切换默认 sink".into(),
                    sources: vec!["docs/backend-setup.md".into()],
                    code_refs: vec!["crates/kite-stream/src/lib.rs".into()],
                    supersedes: vec![],
                    superseded_by: None,
                    legacy: false,
                    revision: "rev1".into(),
                    url: "https://outline.example.ts.net/doc/1".into(),
                    body_preview: "切换默认音频 sink 会触发 PulseAudio cleanup_time_events abort"
                        .into(),
                },
                IndexedKnowledgeEntry {
                    id: "k-draft".into(),
                    outline_id: "doc-2".into(),
                    project: "kite".into(),
                    title: "临时草稿：音频编码测试".into(),
                    kind: Some("project_state".into()),
                    status: "draft".into(),
                    author: "agy@wen-mac".into(),
                    tags: vec!["音频".into()],
                    updated_at: "2026-12-07T08:00:00Z".into(),
                    trigger: "验证 Opus 码率时".into(),
                    summary: "待整理草稿".into(),
                    sources: vec!["docs/testing.md".into()],
                    code_refs: vec![],
                    supersedes: vec![],
                    superseded_by: None,
                    legacy: false,
                    revision: "rev2".into(),
                    url: "https://outline.example.ts.net/doc/2".into(),
                    body_preview: "草稿正文".into(),
                },
            ],
        }
    }

    #[test]
    fn cjk_bigram_and_mixed_latin_search_matches_and_respects_status_filters() {
        let tokens = tokenize("PulseAudio 音频采集_v2");
        assert!(tokens.contains(&"pulseaudio".to_string()));
        assert!(tokens.contains(&"音频".to_string()));
        assert!(tokens.contains(&"频采".to_string()));
        assert!(tokens.contains(&"采集".to_string()));
        assert!(tokens.contains(&"v2".to_string()));

        let cache = sample_cache();
        // Default status filter is "verified", excluding "draft"
        let hits = search_local_index(
            &cache,
            "音频采集",
            Some("kite"),
            None,
            "verified",
            false,
            10,
        );
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].entry.id, "k-audio");

        // Status filter "draft" finds the draft entry
        let drafts = search_local_index(&cache, "音频", Some("kite"), None, "draft", false, 10);
        assert_eq!(drafts.len(), 1);
        assert_eq!(drafts[0].entry.id, "k-draft");

        // Kind filter works
        let none_match = search_local_index(
            &cache,
            "音频",
            Some("kite"),
            Some("decision"),
            "verified",
            false,
            10,
        );
        assert!(none_match.is_empty());
    }

    #[test]
    fn rrf_fusion_combines_remote_and_local_hits() {
        let cache = sample_cache();
        let local = search_local_index(
            &cache,
            "PulseAudio",
            Some("kite"),
            None,
            "verified",
            false,
            5,
        );
        let remote = vec![RemoteSearchHit {
            id: "k-audio".into(),
            outline_id: "doc-1".into(),
            title: "Sunshine 音频采集与 PulseAudio 崩溃规避".into(),
            project: "kite".into(),
            kind: Some("pitfall".into()),
            status: "verified".into(),
            author: "codex@wen-mac".into(),
            tags: vec!["sunshine".into()],
            updated_at: "2026-12-06T10:00:00Z".into(),
            trigger: "排查桌面音频无声时".into(),
            summary: "保持 stream_audio = enabled".into(),
            code_refs: vec![],
            revision: "rev1".into(),
            snippet: "remote snippet".into(),
            url: "https://outline.example.ts.net/doc/1".into(),
        }];
        let fused = fuse_hybrid_results(remote, local, 5);
        assert_eq!(fused.len(), 1);
        assert_eq!(fused[0].match_source, "hybrid");
    }

    #[test]
    fn duplicate_detector_flags_overlapping_topic_in_same_project() {
        let cache = sample_cache();
        let similar = find_similar_candidates(
            &cache,
            "kite",
            "Sunshine 音频采集 PulseAudio 崩溃",
            "排查桌面音频无声或 PulseAudio abort",
            "保持 stream_audio = enabled",
            &["sunshine".into(), "pulseaudio".into()],
            "body",
            None,
        );
        assert_eq!(similar.len(), 1);
        assert_eq!(similar[0].id, "k-audio");

        // Different project should not flag
        let other_proj = find_similar_candidates(
            &cache,
            "other-project",
            "Sunshine 音频采集 PulseAudio 崩溃",
            "排查桌面音频无声或 PulseAudio abort",
            "保持 stream_audio = enabled",
            &["sunshine".into()],
            "body",
            None,
        );
        assert!(other_proj.is_empty());
    }
}
