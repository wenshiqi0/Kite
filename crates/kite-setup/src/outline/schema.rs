use crate::{Result, SetupError};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{
    collections::BTreeMap,
    fs,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

pub const MAX_TITLE_CHARS: usize = 200;
pub const MAX_TRIGGER_CHARS: usize = 200;
pub const MAX_SUMMARY_CHARS: usize = 200;
pub const MAX_BODY_BYTES: usize = 32 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KnowledgeKind {
    Decision,
    Pitfall,
    Convention,
    Environment,
    Reference,
    ProjectState,
}

impl KnowledgeKind {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "decision" => Some(Self::Decision),
            "pitfall" => Some(Self::Pitfall),
            "convention" => Some(Self::Convention),
            "environment" => Some(Self::Environment),
            "reference" => Some(Self::Reference),
            "project_state" => Some(Self::ProjectState),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Decision => "decision",
            Self::Pitfall => "pitfall",
            Self::Convention => "convention",
            Self::Environment => "environment",
            Self::Reference => "reference",
            Self::ProjectState => "project_state",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KnowledgeStatus {
    Draft,
    Verified,
    Deprecated,
}

impl KnowledgeStatus {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "draft" => Some(Self::Draft),
            "verified" => Some(Self::Verified),
            "deprecated" => Some(Self::Deprecated),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Draft => "draft",
            Self::Verified => "verified",
            Self::Deprecated => "deprecated",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KnowledgeMetadata {
    pub id: String,
    pub kind: Option<String>,
    pub status: String,
    pub project: String,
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
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedOutlineDoc {
    pub metadata: KnowledgeMetadata,
    pub body: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedKnowledgeEntry {
    pub id: String,
    pub title: String,
    pub display_title: String,
    pub project: String,
    pub status: String,
    pub author: String,
    pub tags: Vec<String>,
    pub sources: Vec<String>,
    pub updated_or_created: String,
    pub publish: bool,
    pub formatted_markdown: String,
}

#[derive(Debug, Clone)]
pub struct ValidatedSubmitEntry {
    pub id: Option<String>,
    pub expected_revision: Option<String>,
    pub idempotency_key: String,
    pub title: String,
    pub kind: KnowledgeKind,
    pub trigger: String,
    pub summary: String,
    pub body: String,
    pub project: String,
    pub status: KnowledgeStatus,
    pub author: String,
    pub tags: Vec<String>,
    pub sources: Vec<String>,
    pub code_refs: Vec<String>,
    pub supersedes: Vec<String>,
    pub force_new: bool,
}

pub fn unix_now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Formats a Unix timestamp (seconds since 1970-01-01T00:00:00Z) as `YYYY-MM-DDTHH:MM:SSZ`
/// using Howard Hinnant's civil-from-days algorithm (zero external dependencies).
pub fn format_unix_secs_utc(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let secs_of_day = secs.rem_euclid(86_400);
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

pub fn utc_now_iso8601() -> String {
    format_unix_secs_utc(unix_now_secs())
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = year - i64::from(month <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = u64::from(month);
    let d = u64::from(day);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe as i64 - 719_468
}

/// Parses ISO-8601 UTC/date strings (`YYYY-MM-DDTHH:MM:SSZ`, `YYYY-MM-DDTHH:MM:SS.fffZ`,
/// `YYYY-MM-DDTHH:MM:SS+HH:MM`, or `YYYY-MM-DD`) into Unix seconds.
pub fn parse_iso8601_unix_secs(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.len() < 10 {
        return None;
    }
    let bytes = s.as_bytes();
    if bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    let year: i64 = s[0..4].parse().ok()?;
    let month: u32 = s[5..7].parse().ok()?;
    let day: u32 = s[8..10].parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let base_days = days_from_civil(year, month, day);
    if s.len() == 10 {
        return Some(base_days * 86_400);
    }
    if !matches!(bytes[10], b'T' | b't' | b' ') || s.len() < 19 {
        return None;
    }
    if bytes[13] != b':' || bytes[16] != b':' {
        return None;
    }
    let hour: i64 = s[11..13].parse().ok()?;
    let min: i64 = s[14..16].parse().ok()?;
    let sec: i64 = s[17..19].parse().ok()?;
    if !(0..=23).contains(&hour) || !(0..=59).contains(&min) || !(0..=60).contains(&sec) {
        return None;
    }
    let mut tz_offset_secs: i64 = 0;
    let mut rest = &s[19..];
    if let Some(after_dot) = rest.strip_prefix('.') {
        let frac_len = after_dot.bytes().take_while(|b| b.is_ascii_digit()).count();
        rest = &after_dot[frac_len..];
    }
    if let Some(tz) = rest.strip_prefix('+').or_else(|| rest.strip_prefix('-')) {
        let sign = if rest.starts_with('-') { -1 } else { 1 };
        let clean: String = tz.chars().filter(|c| *c != ':').collect();
        if clean.len() == 4
            && let (Ok(th), Ok(tm)) = (clean[0..2].parse::<i64>(), clean[2..4].parse::<i64>())
        {
            tz_offset_secs = sign * (th * 3_600 + tm * 60);
        }
    }
    Some(base_days * 86_400 + hour * 3_600 + min * 60 + sec - tz_offset_secs)
}

pub fn extract_knowledge_id_marker(text: &str) -> Option<String> {
    let needle = "knowledge-id:";
    let idx = text.find(needle)?;
    let rest = text[idx + needle.len()..].trim_start();
    let id: String = rest
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    if id.is_empty() { None } else { Some(id) }
}

fn is_horizontal_rule(line: &str) -> bool {
    let t = line.trim();
    if t.len() < 3 {
        return false;
    }
    let ch = t.chars().next().unwrap_or(' ');
    matches!(ch, '-' | '*' | '_') && t.chars().all(|c| c == ch || c.is_whitespace())
}

fn strip_markdown_bullet(line: &str) -> Option<&str> {
    // Outline's Markdown roundtrip normalizes unordered lists to '*',
    // even when the writer supplied '-'.
    line.strip_prefix("- ")
        .or_else(|| line.strip_prefix("* "))
        .or_else(|| line.strip_prefix("+ "))
}

/// Strips a leading `> **Knowledge Metadata**` blockquote header (and following horizontal rule)
/// if present, returning clean body markdown so re-submitting can never create nested headers.
pub fn strip_metadata_header(raw: &str) -> String {
    let normalized = raw.replace("\r\n", "\n");
    let lines: Vec<&str> = normalized.lines().collect();
    let mut idx = 0usize;
    while idx < lines.len() && lines[idx].trim().is_empty() {
        idx += 1;
    }
    if idx >= lines.len() {
        return String::new();
    }
    let first = lines[idx].trim_start();
    if !first.starts_with('>') || !first.contains("Knowledge Metadata") {
        return normalized.trim().to_string();
    }
    // Consume consecutive blockquote lines (and any single blank continuation inside header).
    while idx < lines.len() {
        let trimmed = lines[idx].trim_start();
        if trimmed.starts_with('>') {
            idx += 1;
        } else {
            break;
        }
    }
    // Skip blank lines after blockquote, and optional horizontal rule (`---`, `***`, `___`).
    while idx < lines.len() && lines[idx].trim().is_empty() {
        idx += 1;
    }
    if idx < lines.len() && is_horizontal_rule(lines[idx]) {
        idx += 1;
        while idx < lines.len() && lines[idx].trim().is_empty() {
            idx += 1;
        }
    }
    lines[idx..].join("\n").trim().to_string()
}

fn parse_backtick_list(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut rest = raw;
    while let Some(start) = rest.find('`') {
        let after = &rest[start + 1..];
        if let Some(end) = after.find('`') {
            let item = after[..end].trim();
            if !item.is_empty() {
                out.push(item.to_string());
            }
            rest = &after[end + 1..];
        } else {
            break;
        }
    }
    if out.is_empty() {
        for part in raw.split(',') {
            let clean = part.trim().trim_matches('`').trim();
            if !clean.is_empty() {
                out.push(clean.to_string());
            }
        }
    }
    out
}

fn strip_backticks_scalar(raw: &str) -> String {
    let t = raw.trim();
    if let Some(start) = t.find('`') {
        let after = &t[start + 1..];
        if let Some(end) = after.find('`') {
            return after[..end].trim().to_string();
        }
    }
    t.trim_matches('`').trim().to_string()
}

fn extract_inline_fields(line: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for segment in line.split('·') {
        let seg = segment.trim();
        let Some(after_open) = seg.strip_prefix("**") else {
            continue;
        };
        let Some((key, rest)) = after_open.split_once("**") else {
            continue;
        };
        let val = rest.trim().strip_prefix(':').unwrap_or(rest).trim();
        out.push((key.trim().to_ascii_lowercase(), val.to_string()));
    }
    out
}

pub fn truncate_chars(s: &str, max_chars: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let keep = max_chars.saturating_sub(1);
    let mut out: String = trimmed.chars().take(keep).collect();
    out.push('…');
    out
}

pub fn apply_deprecation(
    meta: &mut KnowledgeMetadata,
    old_body: &str,
    now_utc: &str,
    actor: Option<&str>,
    reason: &str,
    superseded_by: Option<&str>,
) -> String {
    meta.status = "deprecated".to_string();
    meta.updated_at = now_utc.to_string();
    if let Some(sup) = superseded_by {
        meta.superseded_by = Some(sup.to_string());
    }

    let trimmed_reason = reason.trim();
    let reason_with_punct = if trimmed_reason.ends_with(['.', '。', '!', '！', '?', '？']) {
        trimmed_reason.to_string()
    } else {
        format!("{trimmed_reason}.")
    };
    let clean_reason = trimmed_reason
        .trim_end_matches(['.', '。', '!', '！'])
        .trim();

    let summary_with_sup = match superseded_by {
        Some(sup) if !clean_reason.contains(sup) => {
            format!("{clean_reason} (superseded by `{sup}`)")
        }
        _ => clean_reason.to_string(),
    };
    let raw_summary = if summary_with_sup.starts_with("[DEPRECATED]") {
        summary_with_sup
    } else {
        format!("[DEPRECATED] {summary_with_sup}")
    };
    meta.summary = truncate_chars(&raw_summary, MAX_SUMMARY_CHARS);

    let trimmed_trigger = meta.trigger.trim();
    if !trimmed_trigger.is_empty() && !trimmed_trigger.starts_with("[DEPRECATED") {
        meta.trigger = truncate_chars(
            &format!("[DEPRECATED - Historical only] {trimmed_trigger}"),
            MAX_TRIGGER_CHARS,
        );
    }

    let sup_note = superseded_by
        .filter(|sup| !trimmed_reason.contains(*sup))
        .map(|sup| format!(" Superseded by `{sup}`."))
        .unwrap_or_default();
    let notice_line = match actor {
        Some(by) => {
            format!("> **Deprecated ({now_utc})** by `{by}`: {reason_with_punct}{sup_note}")
        }
        None => format!("> **Deprecated ({now_utc})**: {reason_with_punct}"),
    };
    let warning_line = "> Do not follow the archived guidance below for current operations.";

    let clean_old = strip_metadata_header(old_body);
    if clean_old.is_empty() {
        format!("{notice_line}\n{warning_line}")
    } else if clean_old.contains("## Historical Content (Deprecated") {
        format!("{notice_line}\n{warning_line}\n\n{clean_old}")
    } else {
        format!(
            "{notice_line}\n{warning_line}\n\n## Historical Content (Deprecated — Reference Only)\n\n{clean_old}"
        )
    }
}

pub fn format_knowledge_markdown_v2(meta: &KnowledgeMetadata, body: &str) -> String {
    let mut header = vec![format!(
        "> **Knowledge Metadata** · `knowledge-id: {}`",
        meta.id
    )];
    let mut summary_parts = Vec::new();
    if let Some(ref kind) = meta.kind
        && !kind.trim().is_empty()
    {
        summary_parts.push(format!("**Kind**: `{}`", kind.trim()));
    }
    summary_parts.push(format!("**Status**: `{}`", meta.status.trim()));
    summary_parts.push(format!("**Project**: `{}`", meta.project.trim()));
    summary_parts.push(format!("**Author**: `{}`", meta.author.trim()));
    header.push(format!("> - {}", summary_parts.join(" · ")));

    if !meta.updated_at.trim().is_empty() {
        header.push(format!("> - **Updated**: `{}`", meta.updated_at.trim()));
    }
    if !meta.trigger.trim().is_empty() {
        header.push(format!("> - **Trigger**: {}", meta.trigger.trim()));
    }
    if !meta.summary.trim().is_empty() {
        header.push(format!("> - **Summary**: {}", meta.summary.trim()));
    }
    if !meta.tags.is_empty() {
        let joined = meta
            .tags
            .iter()
            .map(|t| format!("`{}`", t.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        header.push(format!("> - **Tags**: {joined}"));
    }
    if !meta.code_refs.is_empty() {
        let joined = meta
            .code_refs
            .iter()
            .map(|r| format!("`{}`", r.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        header.push(format!("> - **Code Refs**: {joined}"));
    }
    if !meta.supersedes.is_empty() {
        let joined = meta
            .supersedes
            .iter()
            .map(|s| format!("`{}`", s.trim()))
            .collect::<Vec<_>>()
            .join(", ");
        header.push(format!("> - **Supersedes**: {joined}"));
    }
    if let Some(ref sup) = meta.superseded_by
        && !sup.trim().is_empty()
    {
        header.push(format!("> - **Superseded-By**: `{}`", sup.trim()));
    }
    if !meta.sources.is_empty() {
        header.push("> - **Sources**:".to_string());
        for src in &meta.sources {
            header.push(format!(">   - {}", src.trim()));
        }
    }

    let clean_body = strip_metadata_header(body);
    format!("{}\n\n---\n\n{}\n", header.join("\n"), clean_body.trim())
}

#[allow(clippy::too_many_arguments)]
pub fn format_knowledge_markdown(
    id: &str,
    status: &str,
    project: &str,
    author: &str,
    tags: &[String],
    updated: &str,
    sources: &[String],
    body: &str,
) -> String {
    let meta = KnowledgeMetadata {
        id: id.to_string(),
        kind: None,
        status: status.to_string(),
        project: project.to_string(),
        author: author.to_string(),
        tags: tags.to_vec(),
        updated_at: updated.to_string(),
        trigger: String::new(),
        summary: String::new(),
        sources: sources.to_vec(),
        code_refs: Vec::new(),
        supersedes: Vec::new(),
        superseded_by: None,
        legacy: true,
    };
    format_knowledge_markdown_v2(&meta, body)
}

/// Tolerantly parses either v2 or legacy v1 Outline markdown documents,
/// separating structured metadata from clean body text.
pub fn parse_outline_markdown(
    raw: &str,
    fallback_id: &str,
    fallback_project: &str,
    fallback_title: &str,
    fallback_updated: &str,
) -> ParsedOutlineDoc {
    let normalized = raw.replace("\r\n", "\n");
    let kid = extract_knowledge_id_marker(&normalized).unwrap_or_else(|| fallback_id.to_string());
    let mut kind: Option<String> = None;
    let mut status: Option<String> = None;
    let mut project = fallback_project.to_string();
    let mut author = String::new();
    let mut updated_at = String::new();
    let mut trigger = String::new();
    let mut summary = String::new();
    let mut tags: Vec<String> = Vec::new();
    let mut sources: Vec<String> = Vec::new();
    let mut code_refs: Vec<String> = Vec::new();
    let mut supersedes: Vec<String> = Vec::new();
    let mut superseded_by: Option<String> = None;

    let lines: Vec<&str> = normalized.lines().collect();
    let mut idx = 0usize;
    while idx < lines.len() && lines[idx].trim().is_empty() {
        idx += 1;
    }

    if idx < lines.len()
        && lines[idx].trim_start().starts_with('>')
        && lines[idx].contains("Knowledge Metadata")
    {
        idx += 1;
        let mut in_sources = false;
        while idx < lines.len() {
            let trimmed = lines[idx].trim_start();
            let Some(after_gt) = trimmed.strip_prefix('>') else {
                break;
            };
            idx += 1;
            let content = after_gt.strip_prefix(' ').unwrap_or(after_gt);
            let indent = content.len() - content.trim_start_matches(' ').len();
            let inner = content.trim();

            if in_sources
                && indent >= 2
                && let Some(src_item) = strip_markdown_bullet(inner)
            {
                let clean = src_item.trim();
                if !clean.is_empty() {
                    // Outline escapes literal tildes in portable file paths.
                    sources.push(clean.replace("\\~", "~"));
                }
                continue;
            }
            if let Some(bullet) = strip_markdown_bullet(inner) {
                in_sources = false;
                if bullet.starts_with("**Sources**") {
                    in_sources = true;
                    continue;
                }
                if let Some(rest) = bullet.strip_prefix("**Trigger**") {
                    trigger = rest.trim().strip_prefix(':').unwrap_or(rest).trim().into();
                    continue;
                }
                if let Some(rest) = bullet.strip_prefix("**Summary**") {
                    summary = rest.trim().strip_prefix(':').unwrap_or(rest).trim().into();
                    continue;
                }
                for (key, val) in extract_inline_fields(bullet) {
                    match key.as_str() {
                        "kind" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                kind = Some(v);
                            }
                        }
                        "status" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                status = Some(v);
                            }
                        }
                        "project" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                project = v;
                            }
                        }
                        "author" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                author = v;
                            }
                        }
                        "updated" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                updated_at = v;
                            }
                        }
                        "tags" => {
                            tags = parse_backtick_list(&val);
                        }
                        "code refs" | "code_refs" => {
                            code_refs = parse_backtick_list(&val);
                        }
                        "supersedes" => {
                            supersedes = parse_backtick_list(&val);
                        }
                        "superseded-by" | "superseded_by" => {
                            let v = strip_backticks_scalar(&val);
                            if !v.is_empty() {
                                superseded_by = Some(v);
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
    }

    let resolved_status = if fallback_title.trim_start().starts_with("[DEPRECATED]") {
        "deprecated".to_string()
    } else {
        status.unwrap_or_else(|| "verified".to_string())
    };
    if updated_at.is_empty() && !fallback_updated.trim().is_empty() {
        updated_at = fallback_updated.trim().to_string();
    }
    let legacy = kind.is_none() || trigger.trim().is_empty() || summary.trim().is_empty();
    let body = strip_metadata_header(&normalized);

    ParsedOutlineDoc {
        metadata: KnowledgeMetadata {
            id: kid,
            kind,
            status: resolved_status,
            project,
            author,
            tags,
            updated_at,
            trigger,
            summary,
            sources,
            code_refs,
            supersedes,
            superseded_by,
            legacy,
        },
        body,
    }
}

fn is_placeholder_source(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.chars().count() < 4 {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "conversation"
            | "chat"
            | "user"
            | "user said"
            | "session"
            | "memory"
            | "none"
            | "null"
            | "n/a"
            | "na"
            | "unknown"
            | "todo"
            | "tbd"
            | "self"
            | "assistant"
            | "context"
            | "prompt"
    )
}

fn is_ephemeral_or_host_local_source(raw: &str) -> bool {
    for part in raw.split_whitespace() {
        let tok = part.trim_matches(|c: char| {
            matches!(c, '`' | '\'' | '"' | '(' | ')' | '[' | ']' | ',' | ';')
        });
        if tok.is_empty() || tok.starts_with("http://") || tok.starts_with("https://") {
            continue;
        }
        let lower = tok.to_ascii_lowercase();
        if tok == "/tmp"
            || tok.starts_with("/tmp/")
            || tok.starts_with("/private/tmp/")
            || tok.starts_with("/var/folders/")
            || tok.starts_with("/private/var/folders/")
            || tok.starts_with("/Users/")
            || tok.starts_with("/home/")
            || lower.contains("\\appdata\\local\\temp\\")
            || lower.contains("/appdata/local/temp/")
        {
            return true;
        }
    }
    false
}

fn is_invalid_code_ref(raw: &str) -> bool {
    let trimmed = raw.trim();
    trimmed.starts_with('/')
        || trimmed.starts_with("~/")
        || trimmed.split(['/', '\\']).any(|seg| seg == "..")
}

fn string_array(entry: &Map<String, Value>, key: &str) -> Vec<String> {
    entry
        .get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

pub fn validate_submit_payload(entry: &Map<String, Value>) -> Result<ValidatedSubmitEntry> {
    let idempotency_key = entry
        .get("idempotency_key")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| SetupError::Config("`idempotency_key` is required".into()))?
        .to_string();

    let title = entry
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| SetupError::Config("`title` is required".into()))?
        .to_string();
    if title.chars().count() > MAX_TITLE_CHARS {
        return Err(SetupError::Config(format!(
            "`title` exceeds {MAX_TITLE_CHARS} characters"
        )));
    }

    let kind_raw = entry
        .get("kind")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            SetupError::Config(
                "`kind` is required (one of: decision, pitfall, convention, environment, reference, project_state)".into(),
            )
        })?;
    let kind = KnowledgeKind::parse(kind_raw).ok_or_else(|| {
        SetupError::Config(format!(
            "invalid `kind` `{kind_raw}`; expected one of: decision, pitfall, convention, environment, reference, project_state"
        ))
    })?;

    let trigger = entry
        .get("trigger")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            SetupError::Config(
                "`trigger` is required (one-sentence recall condition describing when this memory applies)".into(),
            )
        })?
        .to_string();
    if trigger.chars().count() > MAX_TRIGGER_CHARS {
        return Err(SetupError::Config(format!(
            "`trigger` exceeds {MAX_TRIGGER_CHARS} characters"
        )));
    }

    let summary = entry
        .get("summary")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            SetupError::Config("`summary` is required (concise conclusion <= 200 chars)".into())
        })?
        .to_string();
    if summary.chars().count() > MAX_SUMMARY_CHARS {
        return Err(SetupError::Config(format!(
            "`summary` exceeds {MAX_SUMMARY_CHARS} characters"
        )));
    }

    let raw_body = entry
        .get("body")
        .and_then(Value::as_str)
        .ok_or_else(|| SetupError::Config("`body` is required".into()))?;
    let body = strip_metadata_header(raw_body);
    if body.is_empty() {
        return Err(SetupError::Config("`body` must not be empty".into()));
    }
    if body.len() > MAX_BODY_BYTES {
        return Err(SetupError::Config(format!(
            "`body` exceeds {MAX_BODY_BYTES} bytes; distill durable conclusions instead of dumping raw transcripts"
        )));
    }

    let author = entry
        .get("author")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| SetupError::Config("`author` is required (e.g. `agent@host`)".into()))?
        .to_string();

    let project = entry
        .get("project")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("global")
        .to_string();

    let status_raw = entry
        .get("status")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("verified");
    let status = KnowledgeStatus::parse(status_raw).ok_or_else(|| {
        SetupError::Config(format!(
            "invalid `status` `{status_raw}`; expected one of: draft, verified, deprecated"
        ))
    })?;

    let sources = string_array(entry, "sources");
    if sources.is_empty() {
        return Err(SetupError::Config(
            "at least one concrete `sources` item is required".into(),
        ));
    }
    if sources.iter().all(|s| is_placeholder_source(s)) {
        return Err(SetupError::Config(
            "`sources` must include at least one concrete verifiable evidence pointer (file path, commit, URL, command output, or dated artifact), not generic placeholders like `conversation`".into(),
        ));
    }
    if let Some(bad) = sources
        .iter()
        .find(|s| is_ephemeral_or_host_local_source(s))
    {
        return Err(SetupError::Config(format!(
            "`sources` entry `{bad}` uses an ephemeral temp or host-specific absolute home path; use a repo-relative path (e.g. `docs/foo.md:12`), portable `~/...` path, commit hash, or URL instead"
        )));
    }

    let tags = string_array(entry, "tags");
    let code_refs = string_array(entry, "code_refs");
    if let Some(bad_ref) = code_refs.iter().find(|r| is_invalid_code_ref(r)) {
        return Err(SetupError::Config(format!(
            "`code_refs` entry `{bad_ref}` must be a repo-relative path without leading `/` or `..`"
        )));
    }
    let supersedes = string_array(entry, "supersedes");
    let id = entry
        .get("id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let expected_revision = entry
        .get("expected_revision")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let force_new = entry
        .get("force_new")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    Ok(ValidatedSubmitEntry {
        id,
        expected_revision,
        idempotency_key,
        title,
        kind,
        trigger,
        summary,
        body,
        project,
        status,
        author,
        tags,
        sources,
        code_refs,
        supersedes,
        force_new,
    })
}

fn unquote_yaml_scalar(raw: &str) -> String {
    let t = raw.trim();
    if t.len() >= 2 && t.starts_with('\'') && t.ends_with('\'') {
        t[1..t.len() - 1].replace("''", "'")
    } else if t.len() >= 2 && t.starts_with('"') && t.ends_with('"') {
        t[1..t.len() - 1]
            .replace("\\\"", "\"")
            .replace("\\\\", "\\")
            .replace("\\n", "\n")
    } else {
        t.to_string()
    }
}

pub fn parse_yaml_frontmatter(
    yaml_block: &str,
) -> (BTreeMap<String, String>, BTreeMap<String, Vec<String>>) {
    let mut scalars: BTreeMap<String, String> = BTreeMap::new();
    let mut lists: BTreeMap<String, Vec<String>> = BTreeMap::new();

    #[derive(Clone)]
    enum ActiveField {
        None,
        Scalar(String),
        ListItem(String),
    }

    fn has_unclosed_quote(s: &str) -> bool {
        let t = s.trim();
        if let Some(rest) = t.strip_prefix('\'') {
            let single_quotes = rest
                .replace("''", "")
                .chars()
                .filter(|&c| c == '\'')
                .count();
            return single_quotes.is_multiple_of(2);
        }
        if let Some(rest) = t.strip_prefix('"') {
            let mut escaped = false;
            let mut unescaped_quotes = 0usize;
            for ch in rest.chars() {
                if escaped {
                    escaped = false;
                    continue;
                }
                if ch == '\\' {
                    escaped = true;
                } else if ch == '"' {
                    unescaped_quotes += 1;
                }
            }
            return unescaped_quotes.is_multiple_of(2);
        }
        false
    }

    let mut active = ActiveField::None;
    for raw_line in yaml_block.lines() {
        if raw_line.trim().is_empty() || raw_line.trim_start().starts_with('#') {
            continue;
        }
        let indent = raw_line.len() - raw_line.trim_start_matches(' ').len();
        let trimmed = raw_line.trim();

        let continues_quote = match &active {
            ActiveField::Scalar(key) => scalars.get(key).is_some_and(|v| has_unclosed_quote(v)),
            ActiveField::ListItem(key) => lists
                .get(key)
                .and_then(|v| v.last())
                .is_some_and(|v| has_unclosed_quote(v)),
            ActiveField::None => false,
        };

        if continues_quote || (indent > 0 && !trimmed.starts_with("- ") && trimmed != "-") {
            match &active {
                ActiveField::Scalar(key) => {
                    if let Some(prev) = scalars.get_mut(key) {
                        prev.push(' ');
                        prev.push_str(trimmed);
                    }
                    continue;
                }
                ActiveField::ListItem(key) => {
                    if let Some(items) = lists.get_mut(key)
                        && let Some(last) = items.last_mut()
                    {
                        last.push(' ');
                        last.push_str(trimmed);
                    }
                    continue;
                }
                ActiveField::None => {}
            }
        }

        if let Some(item_rest) = trimmed.strip_prefix("- ") {
            if let ActiveField::Scalar(ref key) | ActiveField::ListItem(ref key) = active {
                let k = key.clone();
                lists
                    .entry(k.clone())
                    .or_default()
                    .push(item_rest.trim().to_string());
                active = ActiveField::ListItem(k);
                continue;
            }
        } else if trimmed == "-"
            && let ActiveField::Scalar(ref key) | ActiveField::ListItem(ref key) = active
        {
            let k = key.clone();
            lists.entry(k.clone()).or_default().push(String::new());
            active = ActiveField::ListItem(k);
            continue;
        }

        if indent == 0
            && let Some((k, v)) = trimmed.split_once(':')
        {
            let key = k.trim().to_string();
            let val = v.trim();
            if val.is_empty() || val == "[]" {
                lists.entry(key.clone()).or_default();
                active = ActiveField::Scalar(key);
            } else if val.starts_with('[') && val.ends_with(']') {
                let inner = &val[1..val.len() - 1];
                let items = inner
                    .split(',')
                    .map(unquote_yaml_scalar)
                    .filter(|s| !s.is_empty())
                    .collect();
                lists.insert(key, items);
                active = ActiveField::None;
            } else {
                scalars.insert(key.clone(), val.to_string());
                active = ActiveField::Scalar(key);
            }
        }
    }

    for v in scalars.values_mut() {
        *v = unquote_yaml_scalar(v);
    }
    for vec in lists.values_mut() {
        for item in vec.iter_mut() {
            *item = unquote_yaml_scalar(item);
        }
        vec.retain(|s| !s.trim().is_empty());
    }
    (scalars, lists)
}

pub fn parse_knowledge_file(path: &Path) -> Result<ParsedKnowledgeEntry> {
    let raw = fs::read_to_string(path)?;
    let normalized = raw.replace("\r\n", "\n");
    let Some(after_open) = normalized.strip_prefix("---\n") else {
        return Err(SetupError::Config(format!(
            "{}: missing opening `---` YAML frontmatter",
            path.display()
        )));
    };
    let Some((yaml_part, body_part)) = after_open.split_once("\n---\n") else {
        return Err(SetupError::Config(format!(
            "{}: missing closing `---` YAML frontmatter",
            path.display()
        )));
    };
    let (scalars, lists) = parse_yaml_frontmatter(yaml_part);
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("entry");
    let id = scalars
        .get("id")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| stem.to_string());
    let title = scalars
        .get("title")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| id.clone());
    let project = scalars
        .get("project")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| "global".to_string());
    let status = scalars
        .get("status")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| "draft".to_string());
    let author = scalars
        .get("author")
        .filter(|s| !s.is_empty())
        .cloned()
        .unwrap_or_else(|| "unknown".to_string());
    let kind = scalars
        .get("kind")
        .filter(|s| !s.is_empty())
        .and_then(|s| KnowledgeKind::parse(s).map(|k| k.as_str().to_string()));
    let trigger = scalars.get("trigger").cloned().unwrap_or_default();
    let summary = scalars.get("summary").cloned().unwrap_or_default();
    let tags = lists.get("tags").cloned().unwrap_or_default();
    let sources = lists.get("sources").cloned().unwrap_or_default();
    let code_refs = lists.get("code_refs").cloned().unwrap_or_default();
    let supersedes = lists.get("supersedes").cloned().unwrap_or_default();
    let superseded_by = scalars
        .get("superseded_by")
        .filter(|s| !s.is_empty())
        .cloned();
    let updated_or_created = scalars
        .get("updated_at")
        .filter(|s| !s.is_empty())
        .or_else(|| scalars.get("created_at").filter(|s| !s.is_empty()))
        .cloned()
        .unwrap_or_default();

    let display_title = if status == "deprecated" && !title.starts_with("[DEPRECATED]") {
        format!("[DEPRECATED] {title}")
    } else {
        title.clone()
    };
    let publish = status != "draft";
    let meta = KnowledgeMetadata {
        id: id.clone(),
        kind,
        status: status.clone(),
        project: project.clone(),
        author: author.clone(),
        tags: tags.clone(),
        updated_at: updated_or_created.clone(),
        trigger,
        summary,
        sources: sources.clone(),
        code_refs,
        supersedes,
        superseded_by,
        legacy: false,
    };
    let formatted_markdown = format_knowledge_markdown_v2(&meta, body_part);

    Ok(ParsedKnowledgeEntry {
        id,
        title,
        display_title,
        project,
        status,
        author,
        tags,
        sources,
        updated_or_created,
        publish,
        formatted_markdown,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn utc_iso8601_formats_and_parses_roundtrip() {
        assert_eq!(format_unix_secs_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_unix_secs_utc(1_796_644_800), "2026-12-07T12:00:00Z");
        assert_eq!(
            parse_iso8601_unix_secs("2026-12-07T12:00:00Z"),
            Some(1_796_644_800)
        );
        assert_eq!(
            parse_iso8601_unix_secs("2026-12-07T20:00:00+08:00"),
            Some(1_796_644_800)
        );
        assert_eq!(
            parse_iso8601_unix_secs("2026-11-11T10:46:07.123Z"),
            parse_iso8601_unix_secs("2026-11-11T10:46:07Z")
        );
        assert!(parse_iso8601_unix_secs("2026-12-07").is_some());
    }

    #[test]
    fn v2_markdown_roundtrips_and_never_nests_metadata_headers() {
        let meta = KnowledgeMetadata {
            id: "mem-001".into(),
            kind: Some("pitfall".into()),
            status: "verified".into(),
            project: "kite".into(),
            author: "codex@wen-mac".into(),
            tags: vec!["audio".into(), "sunshine".into()],
            updated_at: "2026-12-07T12:00:00Z".into(),
            trigger: "调试 Sunshine 音频或 PulseAudio 崩溃时".into(),
            summary: "保持 stream_audio = enabled，避免切换默认 sink 触发 PulseAudio abort".into(),
            sources: vec!["docs/backend-setup.md".into()],
            code_refs: vec!["crates/kite-stream/src/lib.rs".into()],
            supersedes: vec!["old-001".into()],
            superseded_by: None,
            legacy: false,
        };
        let rendered = format_knowledge_markdown_v2(&meta, "## 结论\n保持默认 sink。\n");
        let parsed = parse_outline_markdown(&rendered, "fallback", "global", "Title", "");
        assert!(!parsed.metadata.legacy);
        assert_eq!(parsed.metadata.id, "mem-001");
        assert_eq!(parsed.metadata.kind.as_deref(), Some("pitfall"));
        assert_eq!(parsed.metadata.status, "verified");
        assert_eq!(parsed.metadata.project, "kite");
        assert_eq!(parsed.metadata.author, "codex@wen-mac");
        assert_eq!(parsed.metadata.updated_at, "2026-12-07T12:00:00Z");
        assert_eq!(parsed.metadata.trigger, meta.trigger);
        assert_eq!(parsed.metadata.summary, meta.summary);
        assert_eq!(parsed.metadata.tags, meta.tags);
        assert_eq!(parsed.metadata.code_refs, meta.code_refs);
        assert_eq!(parsed.metadata.supersedes, meta.supersedes);
        assert_eq!(parsed.metadata.sources, meta.sources);
        assert_eq!(parsed.body, "## 结论\n保持默认 sink。");

        // Re-formatting even if caller accidentally passes full rendered text must not nest headers.
        let re_rendered = format_knowledge_markdown_v2(&meta, &rendered);
        assert_eq!(re_rendered.matches("Knowledge Metadata").count(), 1);
        assert_eq!(re_rendered, rendered);
    }

    #[test]
    fn tolerantly_parses_legacy_v1_outline_documents() {
        let legacy_md = concat!(
            "> **Knowledge Metadata** · `knowledge-id: leg-42`\n",
            "> - **Status**: `verified` · **Project**: `kite` · **Author**: `codex@wen.linux`\n",
            "> - **Tags**: `android`, `media`\n",
            "> - **Updated**: `2026-11-11T10:46:07+00:00`\n",
            "> - **Sources**:\n",
            ">   - commit abc123\n",
            "\n---\n\n",
            "## 正文\n旧版内容。\n"
        );
        let parsed = parse_outline_markdown(legacy_md, "doc-uuid", "global", "旧标题", "");
        assert!(parsed.metadata.legacy);
        assert_eq!(parsed.metadata.id, "leg-42");
        assert_eq!(parsed.metadata.kind, None);
        assert_eq!(parsed.metadata.status, "verified");
        assert_eq!(parsed.metadata.project, "kite");
        assert_eq!(parsed.metadata.tags, vec!["android", "media"]);
        assert_eq!(parsed.metadata.sources, vec!["commit abc123"]);
        assert_eq!(parsed.body, "## 正文\n旧版内容。");
    }

    #[test]
    fn parses_outline_normalized_markdown_bullets() {
        // The actual documents.info Markdown includes a blank quote line,
        // '*' list markers, and an escaped tilde in portable source paths.
        let markdown = concat!(
            "> **Knowledge Metadata** · `knowledge-id: mem-star`\n",
            ">\n",
            "> * **Kind**: `pitfall` · **Status**: `draft` · **Project**: `kite` · **Author**: `codex@wen-t10`\n",
            "> * **Updated**: `2026-12-08T07:46:06Z`\n",
            "> * **Trigger**: 读取 Outline 记忆时\n",
            "> * **Summary**: 保留 Markdown 往返后的元数据\n",
            "> * **Tags**: `outline`, `dream`\n",
            "> * **Code Refs**: `crates/kite-setup/src/outline/schema.rs`\n",
            "> * **Supersedes**: `mem-old`\n",
            "> * **Superseded-By**: `mem-new`\n",
            "> * **Sources**:\n",
            ">   * https://example.com/evidence\n",
            ">   * \\~/workspace/evidence.json\n",
            "\n---\n\n",
            "## 正文\n保留。\n"
        );
        let parsed = parse_outline_markdown(markdown, "doc-uuid", "global", "Title", "");
        let meta = parsed.metadata;
        assert!(!meta.legacy);
        assert_eq!(meta.id, "mem-star");
        assert_eq!(meta.kind.as_deref(), Some("pitfall"));
        assert_eq!(meta.status, "draft");
        assert_eq!(meta.project, "kite");
        assert_eq!(meta.author, "codex@wen-t10");
        assert_eq!(meta.updated_at, "2026-12-08T07:46:06Z");
        assert_eq!(meta.trigger, "读取 Outline 记忆时");
        assert_eq!(meta.summary, "保留 Markdown 往返后的元数据");
        assert_eq!(meta.tags, vec!["outline", "dream"]);
        assert_eq!(
            meta.code_refs,
            vec!["crates/kite-setup/src/outline/schema.rs"]
        );
        assert_eq!(meta.supersedes, vec!["mem-old"]);
        assert_eq!(meta.superseded_by.as_deref(), Some("mem-new"));
        assert_eq!(
            meta.sources,
            vec!["https://example.com/evidence", "~/workspace/evidence.json"]
        );
        assert_eq!(parsed.body, "## 正文\n保留。");
    }

    #[test]
    fn validates_submit_payload_strictly() {
        let bad_missing = json!({
            "idempotency_key": "k1",
            "title": "Test",
            "body": "Body",
            "author": "codex@mac",
            "sources": ["docs/spec/architecture.md"]
        });
        assert!(validate_submit_payload(bad_missing.as_object().unwrap()).is_err());

        let bad_source = json!({
            "idempotency_key": "k2",
            "title": "Test",
            "kind": "decision",
            "trigger": "When editing auth",
            "summary": "Use tailscale first",
            "body": "Details",
            "author": "codex@mac",
            "sources": ["conversation", "chat"]
        });
        assert!(validate_submit_payload(bad_source.as_object().unwrap()).is_err());

        let bad_body = json!({
            "idempotency_key": "k3",
            "title": "Test",
            "kind": "decision",
            "trigger": "When editing auth",
            "summary": "Use tailscale first",
            "body": "x".repeat(MAX_BODY_BYTES + 1),
            "author": "codex@mac",
            "sources": ["rfcs/0038-ssh-key-fallback-connectivity.md"]
        });
        assert!(validate_submit_payload(bad_body.as_object().unwrap()).is_err());

        let good = json!({
            "idempotency_key": "k4",
            "title": "Dual-mode SSH fallback",
            "kind": "decision",
            "trigger": "修改 SSH 或主机连接逻辑时",
            "summary": "优先 Tailscale 免密钥，非 Tailscale 回退 Ed25519 + 严格指纹校验",
            "body": "详见 RFC 0038。",
            "author": "codex@mac",
            "sources": [
                "rfcs/0038-ssh-key-fallback-connectivity.md",
                "~/.gemini/rules.md",
                "/etc/systemd/system/kite.service",
                "https://example.com/rfc-0038"
            ],
            "code_refs": ["crates/kite-ssh/src/lib.rs"]
        });
        let validated = validate_submit_payload(good.as_object().unwrap()).unwrap();
        assert_eq!(validated.status, KnowledgeStatus::Verified);
        assert_eq!(validated.kind, KnowledgeKind::Decision);

        for bad_src in [
            "/var/folders/1h/abc/T/kite-eval/global/AGENTS.md:2-3",
            "/tmp/debug-run.log",
            "/Users/alice/workspace/kite/docs/a.md",
            "/home/bob/kite/docs/a.md",
        ] {
            let bad = json!({
                "idempotency_key": "k-bad-src",
                "title": "Bad source path",
                "kind": "convention",
                "trigger": "When writing rules",
                "summary": "Must reject ephemeral or host-local path",
                "body": "Details",
                "author": "codex@mac",
                "sources": [bad_src]
            });
            let err = validate_submit_payload(bad.as_object().unwrap())
                .unwrap_err()
                .to_string();
            assert!(
                err.contains("ephemeral"),
                "expected ephemeral error for `{bad_src}`, got: {err}"
            );
        }

        for bad_ref in ["/abs/path.rs", "../escape.rs", "~/local.rs"] {
            let bad = json!({
                "idempotency_key": "k-bad-ref",
                "title": "Bad code ref",
                "kind": "pitfall",
                "trigger": "When editing code",
                "summary": "Must reject non-relative code_refs",
                "body": "Details",
                "author": "codex@mac",
                "sources": ["docs/testing.md"],
                "code_refs": [bad_ref]
            });
            let err = validate_submit_payload(bad.as_object().unwrap())
                .unwrap_err()
                .to_string();
            assert!(
                err.contains("repo-relative"),
                "expected repo-relative error for `{bad_ref}`, got: {err}"
            );
        }
    }

    #[test]
    fn apply_deprecation_rewrites_summary_trigger_and_quarantines_body_idempotently() {
        let mut meta = KnowledgeMetadata {
            id: "seed-legacy-herdr-flag".into(),
            kind: Some("pitfall".into()),
            status: "verified".into(),
            project: "kite".into(),
            author: "codex@wen.linux".into(),
            tags: vec!["herdr".into()],
            updated_at: "2026-12-01T00:00:00Z".into(),
            trigger: "排查 Herdr 连接异常需要回退旧桥接协议时".into(),
            summary: "设置 USE_LEGACY_HERDR_BRIDGE=1 可临时切回旧桥接".into(),
            sources: vec!["crates/kite-terminal/src/lib.rs".into()],
            code_refs: vec!["crates/kite-terminal/src/lib.rs".into()],
            supersedes: vec![],
            superseded_by: None,
            legacy: false,
        };
        let body = apply_deprecation(
            &mut meta,
            "## 临时方案\n设置 `USE_LEGACY_HERDR_BRIDGE=1`。",
            "2026-12-07T19:20:00Z",
            Some("codex"),
            "旧开关已彻底移除，不再有效。",
            None,
        );
        assert_eq!(meta.status, "deprecated");
        assert_eq!(meta.updated_at, "2026-12-07T19:20:00Z");
        assert!(meta.summary.starts_with("[DEPRECATED] "));
        assert!(!meta.summary.contains("可临时切回旧桥接"));
        assert!(meta.trigger.starts_with("[DEPRECATED - Historical only] "));
        assert!(meta.trigger.contains("Herdr"));
        assert!(body.contains(
            "> **Deprecated (2026-12-07T19:20:00Z)** by `codex`: 旧开关已彻底移除，不再有效。"
        ));
        assert!(!body.contains("。."));
        assert!(body.contains("## Historical Content (Deprecated — Reference Only)"));
        assert!(body.contains("## 临时方案"));

        // Second deprecation call should not double-nest the historical heading or trigger prefix.
        let body2 = apply_deprecation(
            &mut meta,
            &body,
            "2026-12-07T19:25:00Z",
            Some("codex"),
            "补充指向新文档",
            Some("new-herdr-doc"),
        );
        assert_eq!(
            body2.matches("## Historical Content (Deprecated").count(),
            1
        );
        assert_eq!(meta.trigger.matches("[DEPRECATED").count(), 1);
        assert_eq!(meta.superseded_by.as_deref(), Some("new-herdr-doc"));
        assert!(meta.summary.contains("new-herdr-doc"));
    }
}
