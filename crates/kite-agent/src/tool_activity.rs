//! Single derivation point for semantic tool activity across all providers and clients.
//! Every row derives verb (`kind`), optional model-authored `intent`, sanitized `target`,
//! optional compact `detail`, authoritative `phase`, wait/poll `waits_for`, and `hidden`.
use crate::{Block, Item, Role, Tool};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;

pub const MAX_INTENT_GRAPHEMES: usize = 60;
pub const MAX_TARGET_GRAPHEMES: usize = 48;
pub const MAX_DETAIL_GRAPHEMES: usize = 48;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActivityKind {
    Read,
    Edit,
    Create,
    DeleteClean,
    Search,
    List,
    Test,
    Build,
    Run,
    SendInput,
    Logs,
    GitInspect,
    GitWrite,
    Install,
    Process,
    Request,
    WebSearch,
    WebRead,
    Browser,
    Desktop,
    Screenshot,
    Image,
    Plan,
    SubagentSpawn,
    SubagentWait,
    WaitCommand,
    Mcp,
    Script,
    Other,
    SwitchMode,
}

impl ActivityKind {
    /// Significance priority for picking the primary operation across shell chains,
    /// multi-step JS `exec` scripts, and collapsed group headlines. Higher wins.
    pub fn significance(self) -> u8 {
        match self {
            Self::DeleteClean => 100,
            Self::GitWrite => 95,
            Self::Test => 90,
            Self::Build => 85,
            Self::Install => 80,
            Self::Create => 78,
            Self::Edit => 75,
            Self::SubagentSpawn => 72,
            Self::Logs => 70,
            Self::Request => 65,
            Self::Browser => 62,
            Self::Desktop => 60,
            Self::Screenshot => 58,
            Self::Process => 55,
            Self::WebSearch => 52,
            Self::WebRead => 50,
            Self::Search => 45,
            Self::Read => 40,
            Self::Image => 38,
            Self::List => 35,
            Self::GitInspect => 30,
            Self::Plan => 28,
            Self::Mcp => 25,
            Self::Run => 20,
            Self::SendInput => 19,
            Self::Script => 15,
            Self::Other => 10,
            Self::SubagentWait => 5,
            Self::WaitCommand => 1,
            Self::SwitchMode => 0,
        }
    }

    pub fn is_wait(self) -> bool {
        matches!(self, Self::WaitCommand | Self::SubagentWait)
    }

    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::Edit => "edit",
            Self::Create => "create",
            Self::DeleteClean => "delete_clean",
            Self::Search => "search",
            Self::List => "list",
            Self::Test => "test",
            Self::Build => "build",
            Self::Run => "run",
            Self::SendInput => "send_input",
            Self::Logs => "logs",
            Self::GitInspect => "git_inspect",
            Self::GitWrite => "git_write",
            Self::Install => "install",
            Self::Process => "process",
            Self::Request => "request",
            Self::WebSearch => "web_search",
            Self::WebRead => "web_read",
            Self::Browser => "browser",
            Self::Desktop => "desktop",
            Self::Screenshot => "screenshot",
            Self::Image => "image",
            Self::Plan => "plan",
            Self::SubagentSpawn => "subagent_spawn",
            Self::SubagentWait => "subagent_wait",
            Self::WaitCommand => "wait_command",
            Self::Mcp => "mcp",
            Self::Script => "script",
            Self::Other => "other",
            Self::SwitchMode => "switch_mode",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum ToolDetail {
    DiffStat { added: u32, removed: u32 },
    Directory { path: String },
    Filter { pattern: String },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolPhase {
    Running,
    Completed,
    Failed,
    Interrupted,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolActivity {
    pub kind: ActivityKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extra_target: Option<String>,
    #[serde(default)]
    pub target_total: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<ToolDetail>,
    pub phase: ToolPhase,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waits_for: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin_kind: Option<ActivityKind>,
    #[serde(default)]
    pub step_total: u32,
    #[serde(default)]
    pub hidden: bool,
}

// --- Zero-dependency extended grapheme cluster helpers ----------------------

fn is_combining_or_extend(c: char) -> bool {
    let cp = c as u32;
    matches!(
        cp,
        0x0300..=0x036F // Combining Diacritical Marks
        | 0x1AB0..=0x1AFF // Combining Diacritical Marks Extended
        | 0x1DC0..=0x1DFF // Combining Diacritical Marks Supplement
        | 0x200C // ZWNJ
        | 0x20D0..=0x20FF // Combining Diacritical Marks for Symbols
        | 0xFE00..=0xFE0F // Variation Selectors
        | 0xFE20..=0xFE2F // Combining Half Marks
        | 0x1F3FB..=0x1F3FF // Emoji Skin Tone Modifiers
        | 0xE0020..=0xE007F // Tags
        | 0xE0100..=0xE01EF // Variation Selectors Supplement
    )
}

fn is_regional_indicator(c: char) -> bool {
    ('\u{1F1E6}'..='\u{1F1FF}').contains(&c)
}

/// Byte offsets of the start of each grapheme cluster in `s` (plus `s.len()` at the end).
pub(crate) fn grapheme_boundaries(s: &str) -> Vec<usize> {
    let mut bounds = Vec::new();
    let chars = s.char_indices();
    let mut prev_zwj = false;
    let mut prev_ri_odd = false;
    let mut prev_cr = false;

    for (idx, ch) in chars {
        let extend = !bounds.is_empty()
            && ((prev_cr && ch == '\n')
                || prev_zwj
                || ch == '\u{200D}'
                || is_combining_or_extend(ch)
                || (prev_ri_odd && is_regional_indicator(ch)));

        if !extend {
            bounds.push(idx);
        }

        prev_cr = ch == '\r';
        prev_zwj = ch == '\u{200D}';
        if is_regional_indicator(ch) {
            prev_ri_odd = !extend;
        } else if !is_combining_or_extend(ch) && ch != '\u{200D}' {
            prev_ri_odd = false;
        }
    }
    bounds.push(s.len());
    bounds
}

pub(crate) fn grapheme_count(s: &str) -> usize {
    if s.is_empty() {
        return 0;
    }
    grapheme_boundaries(s).len().saturating_sub(1)
}

pub(crate) fn take_graphemes(s: &str, max: usize) -> String {
    if max == 0 || s.is_empty() {
        return String::new();
    }
    let bounds = grapheme_boundaries(s);
    let count = bounds.len().saturating_sub(1);
    if count <= max {
        return s.to_owned();
    }
    s[..bounds[max]].to_owned()
}

fn truncate_tail(s: &str, max: usize) -> String {
    if max == 0 || s.is_empty() {
        return String::new();
    }
    let bounds = grapheme_boundaries(s);
    let count = bounds.len().saturating_sub(1);
    if count <= max {
        return s.to_owned();
    }
    if max == 1 {
        return "…".into();
    }
    let mut out = s[..bounds[max - 1]].trim_end().to_owned();
    out.push('…');
    out
}

fn truncate_path_middle(s: &str, max: usize) -> String {
    if max == 0 || s.is_empty() {
        return String::new();
    }
    let bounds = grapheme_boundaries(s);
    let count = bounds.len().saturating_sub(1);
    if count <= max {
        return s.to_owned();
    }
    if max <= 3 {
        return truncate_tail(s, max);
    }
    if let Some((prefix, tail)) = s.rsplit_once('/') {
        let tail_count = grapheme_count(tail);
        if tail_count + 2 <= max {
            let lead_budget = max - tail_count - 2; // "…/"
            if lead_budget >= 3 {
                let lead = take_graphemes(prefix, lead_budget);
                let lead = lead.trim_end_matches('/');
                return format!("{lead}…/{tail}");
            }
            return format!("…/{tail}");
        }
    }
    // Fall back to balanced middle ellipsis.
    let head_len = (max - 1) / 2;
    let tail_len = max - 1 - head_len;
    let head = &s[..bounds[head_len]];
    let tail = &s[bounds[count - tail_len]..];
    format!("{head}…{tail}")
}

// --- Hard secret redaction & sanitization -----------------------------------

fn is_secret_prefix(token: &str) -> bool {
    let lower = token.to_ascii_lowercase();
    lower.starts_with("sk-")
        || lower.starts_with("sk_live_")
        || lower.starts_with("sk_test_")
        || lower.starts_with("pk_live_")
        || lower.starts_with("ghp_")
        || lower.starts_with("gho_")
        || lower.starts_with("ghu_")
        || lower.starts_with("ghs_")
        || lower.starts_with("ghr_")
        || lower.starts_with("github_pat_")
        || lower.starts_with("glpat-")
        || lower.starts_with("npm_")
        || lower.starts_with("pypi-")
        || lower.starts_with("xoxb-")
        || lower.starts_with("xoxp-")
        || lower.starts_with("xoxa-")
        || lower.starts_with("xoxr-")
        || lower.starts_with("xoxs-")
        || lower.starts_with("aiza")
        || token.starts_with("AKIA")
        || token.starts_with("ASIA")
        || token.starts_with("eyJ") && token.matches('.').count() >= 2
}

fn strip_redaction_delimiters(token: &str) -> &str {
    token.trim_matches(|c: char| {
        matches!(
            c,
            '"' | '\''
                | '('
                | ')'
                | '['
                | ']'
                | '<'
                | '>'
                | '{'
                | '}'
                | ','
                | ';'
                | '`'
                | '：'
                | '，'
                | '；'
                | '、'
                | '。'
                | '（'
                | '）'
                | '「'
                | '」'
                | '【'
                | '】'
                | '“'
                | '”'
                | '‘'
                | '’'
        )
    })
}

fn is_base64_secret_token(s: &str) -> bool {
    if s.len() < 32
        || s.starts_with('/')
        || s.starts_with("./")
        || s.starts_with("~/")
        || s.contains('.')
    {
        return false;
    }
    if !s
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'='))
    {
        return false;
    }
    let has_digit = s.bytes().any(|b| b.is_ascii_digit());
    let upper_count = s.bytes().filter(|b| b.is_ascii_uppercase()).count();
    let lower_count = s.bytes().filter(|b| b.is_ascii_lowercase()).count();
    (has_digit && (upper_count > 0 || lower_count > 0))
        || (upper_count >= 6 && lower_count >= 6)
        || (s.ends_with('=') && (upper_count > 0 || lower_count > 0))
}

fn is_long_opaque_secret(token: &str) -> bool {
    let trimmed = strip_redaction_delimiters(token);
    if trimmed.len() < 32 {
        return false;
    }
    // Check whole token first for slash-containing base64 (B-4: e.g. `ABCDEFGHIJKLMNO/PQRSTUVWXYZ123456789`).
    if !trimmed.contains("://") && is_base64_secret_token(trimmed) {
        return true;
    }
    // Do not redact normal file paths or domain/path segments unless a single segment is opaque.
    if trimmed.contains('/') && !trimmed.contains("://") {
        return trimmed.split('/').any(|seg| {
            seg.len() >= 32
                && (seg.bytes().all(|b| b.is_ascii_hexdigit())
                    || (seg.bytes().all(|b| {
                        b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'_' | b'-')
                    }) && ((seg.bytes().any(|b| b.is_ascii_digit())
                        && seg.bytes().any(|b| b.is_ascii_uppercase())
                        && seg.bytes().any(|b| b.is_ascii_lowercase()))
                        || (seg.bytes().filter(|b| b.is_ascii_uppercase()).count() >= 6
                            && seg.bytes().filter(|b| b.is_ascii_lowercase()).count() >= 6))))
        });
    }
    if trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return true;
    }
    if trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'=' | b'_' | b'-'))
        && !trimmed.contains('.')
    {
        let has_digit = trimmed.bytes().any(|b| b.is_ascii_digit());
        let upper_count = trimmed.bytes().filter(|b| b.is_ascii_uppercase()).count();
        let lower_count = trimmed.bytes().filter(|b| b.is_ascii_lowercase()).count();
        if has_digit && (upper_count > 0 || lower_count > 0) {
            return true;
        }
        // Alpha-only base64 / high-entropy opaque tokens (≥ 32 chars, no `_` or `-`).
        if !trimmed.contains(['_', '-']) && upper_count >= 6 && lower_count >= 6 {
            return true;
        }
        // Base64 padded/url-safe endings.
        if (trimmed.ends_with('=') || trimmed.contains(['+', '/']))
            && upper_count > 0
            && lower_count > 0
        {
            return true;
        }
    }
    false
}

fn is_secret_flag(flag: &str) -> bool {
    let lower = flag.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "--token"
            | "--access-token"
            | "--auth-token"
            | "--api-key"
            | "--apikey"
            | "--password"
            | "--passwd"
            | "--pass"
            | "--secret"
            | "--client-secret"
            | "--bearer"
            | "--authorization"
            | "--auth"
    )
}

fn is_secret_flag_with_eq(token: &str) -> bool {
    let Some((flag, _)) = token.split_once('=') else {
        return false;
    };
    is_secret_flag(flag)
}

fn is_env_assignment(token: &str) -> bool {
    let Some((key, _)) = token.split_once('=') else {
        return false;
    };
    !key.is_empty()
        && !key.starts_with('-')
        && key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && !key.as_bytes()[0].is_ascii_digit()
}

/// Strip userinfo (`user:pass@`), query (`?…`), and fragment (`#…`) from a URL,
/// returning `host/path` (or `host`).
pub(crate) fn sanitize_url(raw: &str) -> Option<String> {
    let trimmed = raw
        .trim()
        .trim_matches(|c: char| matches!(c, '"' | '\'' | '<' | '>' | '(' | ')'));
    if trimmed.chars().any(char::is_whitespace) {
        return None;
    }
    let after_scheme = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .or_else(|| trimmed.strip_prefix("wss://"))
        .or_else(|| trimmed.strip_prefix("ws://"))?;
    // Cut query and fragment first.
    let no_query = after_scheme.split(['?', '#']).next().unwrap_or_default();
    let (authority, path) = match no_query.find('/') {
        Some(idx) => (&no_query[..idx], &no_query[idx..]),
        None => (no_query, ""),
    };
    // Drop userinfo before `@`.
    let host = authority.rsplit('@').next().unwrap_or_default();
    if host.is_empty() {
        return None;
    }
    let clean_path = path.trim_end_matches('/');
    let mut combined = if clean_path.is_empty() {
        host.to_owned()
    } else {
        // Also drop any secret-looking path segment (e.g. token in path).
        let segs: Vec<&str> = clean_path
            .split('/')
            .map(|seg| {
                if is_secret_prefix(seg) || is_long_opaque_secret(seg) {
                    "…"
                } else {
                    seg
                }
            })
            .collect();
        format!("{host}{}", segs.join("/"))
    };
    combined = combined.trim().to_owned();
    (!combined.is_empty()).then_some(combined)
}

/// Check if a token (or any `/` or `\`-separated path segment inside it) starts with a secret prefix (B-4).
fn has_secret_path_segment(token: &str) -> bool {
    if is_secret_prefix(token) {
        return true;
    }
    token.contains(['/', '\\'])
        && !token.contains("://")
        && token.split(['/', '\\']).any(|seg| {
            let s = strip_redaction_delimiters(seg);
            !s.is_empty() && is_secret_prefix(s)
        })
}

/// Trim only outer quote/bracket wrappers without splitting inside a URL/authority token
/// (keeping `,`, `(`, `)`, `:`, `?`, `&`, `@`, `/`, `.` intact!) so RFC-3986 URLs such as
/// `//demo@host/path`, `//demo:ab,cd@host/path`, and `host.test/p(a)?synthetic` are inspected
/// whole before any punctuation splitting runs (B-4).
fn trim_outer_url_wrappers(token: &str) -> &str {
    token.trim_matches(|c: char| {
        matches!(
            c,
            '"' | '\''
                | '`'
                | '“'
                | '”'
                | '‘'
                | '’'
                | '「'
                | '」'
                | '【'
                | '】'
                | '（'
                | '）'
                | '，'
                | '；'
                | '、'
                | '。'
                | '：'
                | '<'
                | '>'
        )
    })
}

/// Detect embedded URLs (including scheme-relative `//host` authorities), userinfo
/// (`//demo@host/path`, `//demo:ab,cd@host/path`, `user:pass@host`), or URL/path query
/// strings (`host.test/p(a)?synthetic`) on a **raw whitespace-split token** before any
/// punctuation splitting runs (B-4). Normal prose questions like `"Why did it fail?"`
/// and `"完成吗？"` are NOT flagged.
fn looks_like_url_or_userinfo(raw_token: &str) -> bool {
    let tok = trim_outer_url_wrappers(raw_token);
    if tok.is_empty() {
        return false;
    }
    if tok.contains("://") || tok.starts_with("//") {
        return true;
    }
    // Inspect EVERY `?` occurrence (not just the first!) so an earlier prose `?` inside the
    // same token (e.g. `Why?(host.test/p?synthetic)`, `打开?见：host.test/p?synthetic`) can never
    // mask a URL/path query string later in the token (B-4).
    for (q_idx, _) in tok.match_indices('?') {
        let before_q = &tok[..q_idx];
        let after_q = &tok[q_idx + 1..];
        if !before_q.is_empty()
            && !after_q.is_empty()
            && (before_q.contains('/') || before_q.contains('.'))
        {
            return true;
        }
        // Trailing `?` on a path-like token (`host/path?`).
        if !before_q.is_empty() && after_q.is_empty() && before_q.contains('/') {
            return true;
        }
    }
    // Inspect EVERY `@` occurrence so an earlier `@` cannot mask later userinfo/authority.
    for (at_idx, _) in tok.match_indices('@') {
        let before_at = &tok[..at_idx];
        let after_at = &tok[at_idx + 1..];
        if !before_at.is_empty()
            && !after_at.is_empty()
            && (before_at.contains(':')
                || after_at.contains('/')
                || after_at.contains('?')
                || (after_at.contains('.') && before_at.contains(',')))
        {
            return true;
        }
    }
    // Also detect leading outer-wrapped URLs with balanced parens/brackets or punctuation prefix
    // (e.g. `(//demo@host/path)`, `检查：//demo@host/path`, `url=//demo@host/path`).
    if tok.contains("//")
        && let Some((_, rest)) = tok.split_once("//")
        && !rest.is_empty()
        && rest
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric() || matches!(c, '[' | '_'))
    {
        return true;
    }
    false
}

/// Normalize all Unicode whitespace and control characters to ASCII spaces and scan
/// raw whitespace-split tokens first for URLs/authorities/userinfo/query strings (NEVER
/// splitting on `,`, `(`, `)` beforehand!), then scan normalized punctuation-delimited
/// atoms and `/` / `\` path segments for any secret signal. Used as a single fail-closed
/// gate for finalized display fields (`finalize_intent`, `finalize_target`, `finalize_detail`,
/// `turn_intent`) (B-4).
pub(crate) fn contains_secret_signal(raw: &str) -> bool {
    let normalized: String = raw
        .chars()
        .map(|c| {
            if c.is_whitespace() || c.is_control() {
                ' '
            } else {
                c
            }
        })
        .collect();
    // Pass 1: inspect raw whitespace-split tokens intact (before splitting on `,`, `(`, `)`, `:`, `?`, `&`).
    for raw_tok in normalized.split(' ') {
        if raw_tok.is_empty() {
            continue;
        }
        if looks_like_url_or_userinfo(raw_tok) {
            return true;
        }
        // Pass 2: split further on quotes and punctuation delimiters to catch composite-quote
        // flags, CJK-prefixed secrets, env vars, credentials, path segments, and opaque tokens.
        for atom in raw_tok.split(|c: char| {
            matches!(
                c,
                '"' | '\''
                    | '`'
                    | '“'
                    | '”'
                    | '‘'
                    | '’'
                    | ':'
                    | '：'
                    | '，'
                    | '；'
                    | '、'
                    | '。'
                    | '（'
                    | '）'
                    | '「'
                    | '」'
                    | '【'
                    | '】'
                    | ','
                    | ';'
                    | '('
                    | ')'
                    | '['
                    | ']'
                    | '{'
                    | '}'
                    | '<'
                    | '>'
                    | '?'
                    | '&'
            )
        }) {
            if atom.is_empty() {
                continue;
            }
            let lower = atom.to_ascii_lowercase();
            if matches!(lower.as_str(), "authorization" | "bearer" | "basic")
                || lower.starts_with("authorization:")
                || lower.starts_with("bearer:")
                || lower.starts_with("basic:")
                || is_secret_flag(atom)
                || is_secret_flag_with_eq(atom)
                || is_env_assignment(atom)
                || has_secret_path_segment(atom)
                || is_long_opaque_secret(atom)
            {
                return true;
            }
        }
    }
    false
}

/// Apply hard redaction across any free-text field before it can leave Rust.
/// Pure URLs are sanitized via `sanitize_url`; any remaining secret signal fails closed (B-4).
pub(crate) fn redact_secrets(raw: &str) -> String {
    let normalized: String = raw
        .chars()
        .map(|c| {
            if c.is_whitespace() || c.is_control() {
                ' '
            } else {
                c
            }
        })
        .collect();
    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if !trimmed.contains(' ') && trimmed.contains("://") {
        let Some(url) = sanitize_url(trimmed) else {
            return String::new();
        };
        return if contains_secret_signal(&url) {
            String::new()
        } else {
            url
        };
    }
    if contains_secret_signal(trimmed) {
        return String::new();
    }
    trimmed.to_owned()
}

pub(crate) fn finalize_turn_intent(raw: &str) -> Option<String> {
    let first_line = raw.trim().lines().next()?.trim();
    if first_line.is_empty() || looks_like_code_or_json(first_line) {
        return None;
    }
    let clean = redact_secrets(first_line);
    if clean.is_empty() || looks_like_code_or_json(&clean) {
        return None;
    }
    Some(take_graphemes(&clean, MAX_INTENT_GRAPHEMES))
}

fn looks_like_code_or_json(s: &str) -> bool {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return true;
    }
    if (trimmed.starts_with('{') && trimmed.ends_with('}'))
        || (trimmed.starts_with('[') && trimmed.ends_with(']'))
    {
        return true;
    }
    trimmed.contains(['{', '}', '`', '\n', '\r'])
        || ["&&", "||", "=>", "$(", "tools.", "*** Begin Patch"]
            .iter()
            .any(|tok| trimmed.contains(tok))
}

fn finalize_intent(raw: &str, tool_name: &str, cmd_line: Option<&str>) -> Option<String> {
    let first_line = raw.trim().lines().next()?.trim();
    if first_line.is_empty()
        || first_line == tool_name
        || Some(first_line) == cmd_line
        || first_line.eq_ignore_ascii_case("MCP tool result")
        || first_line.contains(['{', '}', '`', '|', ';'])
        || ["&&", "=>", "$(", "tools.", "*** Begin Patch"]
            .iter()
            .any(|tok| first_line.contains(tok))
        || first_line.chars().any(char::is_control)
    {
        return None;
    }
    let redacted = redact_secrets(first_line);
    if redacted.is_empty() || looks_like_code_or_json(&redacted) {
        return None;
    }
    Some(truncate_tail(&redacted, MAX_INTENT_GRAPHEMES))
}

fn finalize_target(raw: &str, is_path: bool) -> Option<String> {
    let first_line = raw.trim().lines().next()?.trim();
    if first_line.is_empty() || looks_like_code_or_json(first_line) {
        return None;
    }
    let redacted = redact_secrets(first_line);
    if redacted.is_empty() || looks_like_code_or_json(&redacted) {
        return None;
    }
    Some(if is_path {
        truncate_path_middle(&redacted, MAX_TARGET_GRAPHEMES)
    } else {
        truncate_tail(&redacted, MAX_TARGET_GRAPHEMES)
    })
}

fn finalize_detail(raw: &str) -> Option<String> {
    let first_line = raw.trim().lines().next()?.trim();
    if first_line.is_empty() || looks_like_code_or_json(first_line) {
        return None;
    }
    let redacted = redact_secrets(first_line);
    if redacted.is_empty() || looks_like_code_or_json(&redacted) {
        return None;
    }
    Some(truncate_tail(&redacted, MAX_DETAIL_GRAPHEMES))
}

// --- Path helpers -----------------------------------------------------------

fn format_path_target(raw_path: &str, cwd: Option<&str>) -> Option<String> {
    let trimmed = raw_path
        .trim()
        .trim_matches(|c: char| matches!(c, '"' | '\''));
    if trimmed.is_empty() || trimmed == "." || trimmed == "./" {
        return None;
    }
    let normalized = trimmed.replace('\\', "/");
    let display = if let Some(cwd) = cwd.map(|c| c.trim().replace('\\', "/"))
        && !cwd.is_empty()
    {
        let cwd_clean = cwd.trim_end_matches('/');
        if let Some(rel) = normalized
            .strip_prefix(cwd_clean)
            .and_then(|s| s.strip_prefix('/'))
            && !rel.is_empty()
        {
            rel.to_owned()
        } else {
            path_short(&normalized)
        }
    } else {
        path_short(&normalized)
    };
    finalize_target(&display, true)
}

fn path_short(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        return "/".into();
    }
    if trimmed.starts_with('/') || trimmed.starts_with("~/") {
        // Absolute path without matching cwd: use basename (or last component).
        trimmed.rsplit('/').next().unwrap_or(trimmed).to_owned()
    } else {
        // Already relative path: keep as-is (middle-truncated later if >48 graphemes).
        let stripped = trimmed.strip_prefix("./").unwrap_or(trimmed);
        stripped.to_owned()
    }
}

#[derive(Clone, Debug, Default)]
struct TargetParts {
    target: Option<String>,
    extra_target: Option<String>,
    target_total: u32,
}

fn format_dir_detail(raw_dir: &str, cwd: Option<&str>) -> Option<ToolDetail> {
    let mut dir = format_path_target(raw_dir, cwd)?;
    if !dir.ends_with('/') && !dir.contains('.') {
        dir.push('/');
    }
    let clean = finalize_target(&dir, true)?;
    Some(ToolDetail::Directory { path: clean })
}

fn format_filter_detail(pattern: &str) -> Option<ToolDetail> {
    let clean = finalize_detail(pattern)?;
    Some(ToolDetail::Filter { pattern: clean })
}

fn format_file_list(
    paths: &[String],
    cwd: Option<&str>,
    total_override: Option<usize>,
) -> TargetParts {
    let mut unique = Vec::new();
    for p in paths {
        if let Some(short) = format_path_target(p, cwd)
            && !unique.contains(&short)
        {
            unique.push(short);
        }
    }
    if unique.is_empty() {
        return TargetParts::default();
    }
    let total = total_override.unwrap_or(unique.len()).max(unique.len());
    let extra_target = unique.get(1).cloned();
    TargetParts {
        target: Some(unique.remove(0)),
        extra_target,
        target_total: total.min(u32::MAX as usize) as u32,
    }
}

fn format_clean_targets(paths: &[String]) -> TargetParts {
    let mut items = Vec::new();
    for raw in paths {
        let p = raw.trim().trim_matches(|c: char| matches!(c, '"' | '\''));
        if p.is_empty() || p.starts_with('-') {
            continue;
        }
        let trailing_slash = p.ends_with('/') && p.len() > 1;
        let short = path_short(p);
        let short = if trailing_slash && !short.ends_with('/') {
            format!("{short}/")
        } else {
            short
        };
        if let Some(clean) = finalize_target(&short, true)
            && !items.contains(&clean)
        {
            items.push(clean);
        }
    }
    if items.is_empty() {
        return TargetParts::default();
    }
    let total = items.len().min(u32::MAX as usize) as u32;
    let extra_target = items.get(1).cloned();
    TargetParts {
        target: Some(items.remove(0)),
        extra_target,
        target_total: total,
    }
}

// --- Shell tokenization, unwrapping, and classification ---------------------

/// Quote-aware split of a shell command into top-level chain segments (`&&`, `||`, `;`).
fn split_shell_chain(input: &str) -> Vec<String> {
    let mut segments = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;

    while i < chars.len() {
        let ch = chars[i];
        if escaped {
            current.push(ch);
            escaped = false;
            i += 1;
            continue;
        }
        if ch == '\\' && !in_single {
            current.push(ch);
            escaped = true;
            i += 1;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            current.push(ch);
            i += 1;
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            current.push(ch);
            i += 1;
            continue;
        }
        if !in_single && !in_double {
            if ch == ';' || ch == '\n' {
                let s = current.trim();
                if !s.is_empty() {
                    segments.push(s.to_owned());
                }
                current.clear();
                i += 1;
                continue;
            }
            if (ch == '&' || ch == '|') && chars.get(i + 1) == Some(&ch) {
                let s = current.trim();
                if !s.is_empty() {
                    segments.push(s.to_owned());
                }
                current.clear();
                i += 2;
                continue;
            }
        }
        current.push(ch);
        i += 1;
    }
    let s = current.trim();
    if !s.is_empty() {
        segments.push(s.to_owned());
    }
    segments
}

/// Quote-aware split of one segment on single pipe `|`.
fn split_shell_pipes(segment: &str) -> Vec<String> {
    let mut stages = Vec::new();
    let mut current = String::new();
    let chars: Vec<char> = segment.chars().collect();
    let mut i = 0;
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;

    while i < chars.len() {
        let ch = chars[i];
        if escaped {
            current.push(ch);
            escaped = false;
            i += 1;
            continue;
        }
        if ch == '\\' && !in_single {
            current.push(ch);
            escaped = true;
            i += 1;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            current.push(ch);
            i += 1;
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            current.push(ch);
            i += 1;
            continue;
        }
        if !in_single && !in_double && ch == '|' {
            let s = current.trim();
            if !s.is_empty() {
                stages.push(s.to_owned());
            }
            current.clear();
            i += 1;
            continue;
        }
        current.push(ch);
        i += 1;
    }
    let s = current.trim();
    if !s.is_empty() {
        stages.push(s.to_owned());
    }
    stages
}

/// Quote-aware word splitter that strips outer single/double quotes from tokens.
fn shell_words(input: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut current = String::new();
    let mut has_token = false;
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;

    for ch in input.chars() {
        if escaped {
            current.push(ch);
            escaped = false;
            has_token = true;
            continue;
        }
        if ch == '\\' && !in_single {
            escaped = true;
            has_token = true;
            continue;
        }
        if ch == '\'' && !in_double {
            in_single = !in_single;
            has_token = true;
            continue;
        }
        if ch == '"' && !in_single {
            in_double = !in_double;
            has_token = true;
            continue;
        }
        if !in_single && !in_double && ch.is_whitespace() {
            if has_token {
                words.push(std::mem::take(&mut current));
                has_token = false;
            }
            continue;
        }
        current.push(ch);
        has_token = true;
    }
    if has_token {
        words.push(current);
    }
    words
}

/// Unwrap leading wrappers (`env`, `K=V`, `sudo`, `time`, `timeout N`, `nice`, `nohup`,
/// `bash -lc '...'`, `sh -c '...'`, `zsh -lc '...'`) and strip redirections (`2>&1`, `> file`).
fn unwrap_stage(stage: &str) -> Vec<String> {
    let mut tokens = shell_words(stage);
    for _ in 0..8 {
        // Strip leading env assignments `K=V`.
        while tokens.first().is_some_and(|t| is_env_assignment(t)) {
            tokens.remove(0);
        }
        let Some(first) = tokens.first() else {
            break;
        };
        let prog = first.rsplit('/').next().unwrap_or(first.as_str());
        match prog {
            "env" => {
                tokens.remove(0);
                while tokens.first().is_some_and(|t| {
                    t == "-i" || t == "-0" || is_env_assignment(t) || t.starts_with('-')
                }) {
                    let take_arg = matches!(tokens[0].as_str(), "-u" | "-C" | "-S");
                    tokens.remove(0);
                    if take_arg && !tokens.is_empty() {
                        tokens.remove(0);
                    }
                }
            }
            "sudo" => {
                tokens.remove(0);
                while tokens.first().is_some_and(|t| t.starts_with('-')) {
                    let take_arg = matches!(tokens[0].as_str(), "-u" | "-g" | "-C" | "-p" | "-h");
                    tokens.remove(0);
                    if take_arg && !tokens.is_empty() {
                        tokens.remove(0);
                    }
                }
            }
            "time" | "nohup" | "command" | "exec" => {
                tokens.remove(0);
                while tokens.first().is_some_and(|t| t.starts_with('-')) {
                    tokens.remove(0);
                }
            }
            "nice" => {
                tokens.remove(0);
                if tokens.first().is_some_and(|t| t == "-n") {
                    tokens.remove(0);
                    if !tokens.is_empty() {
                        tokens.remove(0);
                    }
                } else if tokens.first().is_some_and(|t| t.starts_with('-')) {
                    tokens.remove(0);
                }
            }
            "timeout" | "gtimeout" => {
                tokens.remove(0);
                while tokens.first().is_some_and(|t| t.starts_with('-')) {
                    let take_arg = matches!(
                        tokens[0].as_str(),
                        "-k" | "-s" | "--signal" | "--kill-after"
                    );
                    tokens.remove(0);
                    if take_arg && !tokens.is_empty() {
                        tokens.remove(0);
                    }
                }
                // Drop duration argument.
                if !tokens.is_empty() {
                    tokens.remove(0);
                }
            }
            "bash" | "sh" | "zsh" | "dash" => {
                if let Some(c_idx) = tokens
                    .iter()
                    .enumerate()
                    .skip(1)
                    .find(|(_, t)| {
                        matches!(
                            t.as_str(),
                            "-c" | "-lc" | "-cl" | "-ec" | "-ce" | "-lec" | "-lce"
                        )
                    })
                    .map(|(idx, _)| idx)
                    && let Some(inner) = tokens.get(c_idx + 1).cloned()
                {
                    // Recursively handled at chain level when possible; return inner words here.
                    let chain = split_shell_chain(&inner);
                    if chain.len() == 1 {
                        tokens = shell_words(&chain[0]);
                        continue;
                    }
                }
                break;
            }
            _ => break,
        }
    }
    // Strip shell redirections like `2>&1`, `>/dev/null`, `2>err.txt`.
    let mut cleaned = Vec::with_capacity(tokens.len());
    let mut skip_next = false;
    for tok in tokens {
        if skip_next {
            skip_next = false;
            continue;
        }
        if matches!(tok.as_str(), ">" | ">>" | "2>" | "2>>" | "&>" | "<" | "1>") {
            skip_next = true;
            continue;
        }
        if tok.starts_with("2>&")
            || tok.starts_with("1>&")
            || tok.starts_with(">&")
            || tok.starts_with(">/")
            || tok.starts_with("2>/")
            || tok.starts_with("&>/")
        {
            continue;
        }
        cleaned.push(tok);
    }
    cleaned
}

fn is_log_path(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    lower.ends_with(".log")
        || lower.contains("/logs/")
        || lower.contains("/var/log/")
        || lower.starts_with("logs/")
}

#[derive(Clone, Debug)]
struct DerivedAction {
    kind: ActivityKind,
    target: Option<String>,
    extra_target: Option<String>,
    target_total: u32,
    detail: Option<ToolDetail>,
    step_total: u32,
}

impl Default for DerivedAction {
    fn default() -> Self {
        Self {
            kind: ActivityKind::Other,
            target: None,
            extra_target: None,
            target_total: 0,
            detail: None,
            step_total: 0,
        }
    }
}

fn is_password_p_program(prog: &str) -> bool {
    matches!(
        prog,
        "mysql" | "mariadb" | "sshpass" | "psql" | "redis-cli" | "unzip" | "7z" | "docker"
    )
}

/// Remove secret flags/values and `-H "Authorization: ..."` from shell arguments before inspecting them.
fn strip_shell_secret_args(prog: &str, args: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut skip_next = false;
    for arg in args {
        if skip_next {
            skip_next = false;
            continue;
        }
        let lower = arg.to_ascii_lowercase();
        if is_secret_flag(arg) || is_secret_flag_with_eq(arg) {
            if !arg.contains('=') {
                skip_next = true;
            }
            continue;
        }
        if is_password_p_program(prog) && (arg == "-p" || (arg.starts_with("-p") && arg.len() > 2))
        {
            if arg == "-p" {
                skip_next = true;
            }
            continue;
        }
        if matches!(lower.as_str(), "-u" | "--user")
            && matches!(prog, "curl" | "wget" | "http" | "xh")
        {
            skip_next = true;
            continue;
        }
        if matches!(lower.as_str(), "-h" | "--header")
            && matches!(prog, "curl" | "wget" | "http" | "xh")
        {
            // Next argument is an HTTP header (often Authorization / X-Api-Key).
            skip_next = true;
            continue;
        }
        if is_env_assignment(arg) {
            continue;
        }
        out.push(arg.clone());
    }
    out
}

fn parse_grep_args(
    args: &[String],
    cwd: Option<&str>,
) -> (Option<String>, Option<String>, Option<ToolDetail>) {
    let mut pattern: Option<String> = None;
    let mut paths: Vec<String> = Vec::new();
    let mut i = 0;
    let mut end_of_flags = false;
    while i < args.len() {
        let arg = &args[i];
        if !end_of_flags && arg == "--" {
            end_of_flags = true;
            i += 1;
            continue;
        }
        if !end_of_flags && arg.starts_with('-') && arg.len() > 1 {
            if matches!(arg.as_str(), "-e" | "--regexp")
                && let Some(p) = args.get(i + 1)
            {
                if pattern.is_none() {
                    pattern = Some(p.clone());
                }
                i += 2;
                continue;
            }
            if matches!(
                arg.as_str(),
                "-g" | "--glob"
                    | "-t"
                    | "--type"
                    | "-T"
                    | "--type-not"
                    | "-A"
                    | "-B"
                    | "-C"
                    | "-m"
                    | "--max-count"
                    | "--max-depth"
                    | "-f"
                    | "--file"
                    | "--include"
                    | "--exclude"
                    | "--exclude-dir"
            ) {
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if pattern.is_none() {
            pattern = Some(arg.clone());
        } else {
            paths.push(arg.clone());
        }
        i += 1;
    }
    let log_file = paths.iter().find(|p| is_log_path(p)).cloned();
    let first_path = paths.into_iter().next();
    let dir_detail = first_path
        .as_deref()
        .filter(|p| !is_log_path(p))
        .and_then(|p| format_dir_detail(p, cwd));
    (pattern, log_file, dir_detail)
}

fn parse_find_args(args: &[String], cwd: Option<&str>) -> DerivedAction {
    let mut path: Option<String> = None;
    let mut pattern: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if matches!(
            arg.as_str(),
            "-name" | "-iname" | "-path" | "-ipath" | "-regex"
        ) {
            if let Some(val) = args.get(i + 1) {
                pattern = Some(val.clone());
                i += 2;
                continue;
            }
        } else if !arg.starts_with('-')
            && !matches!(arg.as_str(), "!" | "(" | ")")
            && path.is_none()
        {
            path = Some(arg.clone());
        }
        i += 1;
    }
    if let Some(pat) = pattern {
        DerivedAction {
            kind: ActivityKind::Search,
            target: finalize_target(&pat, false),
            detail: path.as_deref().and_then(|p| format_dir_detail(p, cwd)),
            ..Default::default()
        }
    } else {
        DerivedAction {
            kind: ActivityKind::List,
            target: path.as_deref().and_then(|p| format_path_target(p, cwd)),
            detail: None,
            ..Default::default()
        }
    }
}

fn classify_single_stage(stage: &str, cwd: Option<&str>) -> Option<DerivedAction> {
    let tokens = unwrap_stage(stage);
    let prog_raw = tokens.first()?;
    let prog = prog_raw.rsplit('/').next().unwrap_or(prog_raw.as_str());
    let args = strip_shell_secret_args(prog, &tokens[1..]);

    // Pure `cd`/`pushd`/`export`/`set`/`true` are navigation/setup, not significant actions.
    if matches!(
        prog,
        "cd" | "pushd" | "popd" | "export" | "unset" | "set" | "true"
    ) {
        return None;
    }

    // Delete / clean
    if matches!(prog, "rm" | "unlink" | "rmdir" | "trash") {
        let targets: Vec<String> = args
            .iter()
            .filter(|a| !a.starts_with('-'))
            .cloned()
            .collect();
        let parts = format_clean_targets(&targets);
        return Some(DerivedAction {
            kind: ActivityKind::DeleteClean,
            target: parts.target,
            extra_target: parts.extra_target,
            target_total: parts.target_total,
            ..Default::default()
        });
    }

    // Logs (dedicated tools)
    if prog == "journalctl" {
        let unit = args
            .windows(2)
            .find(|w| matches!(w[0].as_str(), "-u" | "--unit"))
            .map(|w| w[1].clone());
        return Some(DerivedAction {
            kind: ActivityKind::Logs,
            target: unit
                .as_deref()
                .and_then(|u| finalize_target(u, false))
                .or_else(|| Some("journald".into())),
            detail: None,
            ..Default::default()
        });
    }
    if prog == "log" && matches!(args.first().map(String::as_str), Some("show" | "stream")) {
        return Some(DerivedAction {
            kind: ActivityKind::Logs,
            target: Some("macOS".into()),
            detail: None,
            ..Default::default()
        });
    }
    if prog == "adb" && args.first().map(String::as_str) == Some("logcat") {
        return Some(DerivedAction {
            kind: ActivityKind::Logs,
            target: Some("adb logcat".into()),
            detail: None,
            ..Default::default()
        });
    }
    if matches!(prog, "docker" | "podman" | "kubectl")
        && args.first().map(String::as_str) == Some("logs")
    {
        let target = args
            .iter()
            .skip(1)
            .find(|a| !a.starts_with('-'))
            .and_then(|s| finalize_target(s, false));
        return Some(DerivedAction {
            kind: ActivityKind::Logs,
            target,
            detail: None,
            ..Default::default()
        });
    }

    // Search (`rg`, `grep`, `find`, `fd`, `ag`)
    if matches!(prog, "rg" | "grep" | "egrep" | "fgrep" | "ag") {
        let (pattern, log_file, dir_detail) = parse_grep_args(&args, cwd);
        if let Some(log) = log_file {
            return Some(DerivedAction {
                kind: ActivityKind::Logs,
                target: format_path_target(&log, cwd),
                detail: pattern.as_deref().and_then(format_filter_detail),
                ..Default::default()
            });
        }
        return Some(DerivedAction {
            kind: ActivityKind::Search,
            target: pattern.as_deref().and_then(|p| finalize_target(p, false)),
            detail: dir_detail,
            ..Default::default()
        });
    }
    if prog == "find" {
        return Some(parse_find_args(&args, cwd));
    }
    if prog == "fd" {
        let positional: Vec<&String> = args.iter().filter(|a| !a.starts_with('-')).collect();
        return Some(DerivedAction {
            kind: ActivityKind::Search,
            target: positional.first().and_then(|p| finalize_target(p, false)),
            detail: positional.get(1).and_then(|p| format_dir_detail(p, cwd)),
            ..Default::default()
        });
    }

    // Read / Logs via `cat`, `head`, `tail`, `less`, `bat`, `sed -n`, `nl`
    if matches!(prog, "cat" | "head" | "tail" | "less" | "bat" | "nl")
        || (prog == "sed" && args.iter().any(|a| a == "-n" || a.starts_with("-n")))
    {
        let mut files = Vec::new();
        let mut i = 0;
        while i < args.len() {
            let a = &args[i];
            if matches!(a.as_str(), "-n" | "-c" | "-e" | "-f") {
                // For `sed -n '1,20p' file`, skip script arg too.
                if prog == "sed" && a == "-n" {
                    i += 2;
                    continue;
                }
                i += 2;
                continue;
            }
            if a.starts_with('-') {
                i += 1;
                continue;
            }
            files.push(a.clone());
            i += 1;
        }
        if let Some(log) = files.iter().find(|f| is_log_path(f)) {
            return Some(DerivedAction {
                kind: ActivityKind::Logs,
                target: format_path_target(log, cwd),
                detail: None,
                ..Default::default()
            });
        }
        let parts = format_file_list(&files, cwd, None);
        return Some(DerivedAction {
            kind: ActivityKind::Read,
            target: parts.target,
            extra_target: parts.extra_target,
            target_total: parts.target_total,
            ..Default::default()
        });
    }

    // List (`ls`, `tree`, `pwd`)
    if matches!(prog, "ls" | "tree" | "exa" | "eza") {
        let dir = args
            .iter()
            .find(|a| !a.starts_with('-'))
            .and_then(|p| format_path_target(p, cwd));
        return Some(DerivedAction {
            kind: ActivityKind::List,
            target: dir,
            detail: None,
            ..Default::default()
        });
    }

    // Git
    if prog == "git" {
        let mut i = 0;
        while i < args.len() && args[i].starts_with('-') {
            if matches!(args[i].as_str(), "-C" | "-c" | "--git-dir" | "--work-tree") {
                i += 2;
            } else {
                i += 1;
            }
        }
        let sub = args.get(i).map(String::as_str).unwrap_or_default();
        let rest = if i < args.len() { &args[i + 1..] } else { &[] };
        return match sub {
            "clean" => Some(DerivedAction {
                kind: ActivityKind::DeleteClean,
                target: Some("git clean".into()),
                detail: None,
                ..Default::default()
            }),
            "grep" => {
                let (pattern, _, dir_detail) = parse_grep_args(rest, cwd);
                Some(DerivedAction {
                    kind: ActivityKind::Search,
                    target: pattern.as_deref().and_then(|p| finalize_target(p, false)),
                    detail: dir_detail,
                    ..Default::default()
                })
            }
            "diff" | "status" | "log" | "show" | "blame" | "rev-parse" | "ls-files" => {
                let path_arg = rest
                    .iter()
                    .find(|a| !a.starts_with('-') && a.as_str() != "--")
                    .and_then(|s| finalize_target(s, s.contains('/')));
                Some(DerivedAction {
                    kind: ActivityKind::GitInspect,
                    target: path_arg.or_else(|| Some(sub.to_owned())),
                    detail: None,
                    ..Default::default()
                })
            }
            "branch"
                if !rest
                    .iter()
                    .any(|a| matches!(a.as_str(), "-d" | "-D" | "-m" | "-M")) =>
            {
                Some(DerivedAction {
                    kind: ActivityKind::GitInspect,
                    target: Some("branch".into()),
                    detail: None,
                    ..Default::default()
                })
            }
            "commit" => {
                let msg = rest
                    .windows(2)
                    .find(|w| matches!(w[0].as_str(), "-m" | "--message"))
                    .and_then(|w| finalize_target(&w[1], false));
                Some(DerivedAction {
                    kind: ActivityKind::GitWrite,
                    target: msg.or_else(|| Some("commit".into())),
                    detail: None,
                    ..Default::default()
                })
            }
            "push" | "pull" | "fetch" | "checkout" | "switch" | "rebase" | "merge"
            | "cherry-pick" | "reset" | "tag" | "stash" | "add" | "worktree" | "branch" => {
                let arg = rest
                    .iter()
                    .find(|a| !a.starts_with('-'))
                    .and_then(|s| finalize_target(s, false));
                let target = match arg {
                    Some(a) => finalize_target(&format!("{sub} {a}"), false),
                    None => Some(sub.to_owned()),
                };
                Some(DerivedAction {
                    kind: ActivityKind::GitWrite,
                    target,
                    detail: None,
                    ..Default::default()
                })
            }
            _ => Some(DerivedAction {
                kind: ActivityKind::GitInspect,
                target: (!sub.is_empty()).then(|| sub.to_owned()),
                detail: None,
                ..Default::default()
            }),
        };
    }

    // Tests
    if let Some(action) = classify_test_or_build(prog, &args) {
        return Some(action);
    }

    // Package install
    if let Some(action) = classify_install(prog, &args) {
        return Some(action);
    }

    // HTTP Request (`curl`, `wget`, `http`, `xh`)
    if matches!(prog, "curl" | "wget" | "http" | "xh") {
        let url = args
            .iter()
            .find_map(|a| sanitize_url(a))
            .and_then(|u| finalize_target(&u, true));
        return Some(DerivedAction {
            kind: ActivityKind::Request,
            target: url,
            detail: None,
            ..Default::default()
        });
    }

    // Process / service management
    if matches!(
        prog,
        "ps" | "lsof" | "kill" | "pkill" | "killall" | "systemctl" | "launchctl" | "pgrep"
    ) || (matches!(prog, "docker" | "podman")
        && matches!(
            args.first().map(String::as_str),
            Some("ps" | "inspect" | "stop" | "start" | "restart" | "rm" | "kill")
        ))
    {
        let target = args
            .iter()
            .find(|a| !a.starts_with('-'))
            .and_then(|a| finalize_target(a, false))
            .or_else(|| Some(prog.to_owned()));
        return Some(DerivedAction {
            kind: ActivityKind::Process,
            target,
            detail: None,
            ..Default::default()
        });
    }

    // Sleep / wait
    if matches!(prog, "sleep" | "wait") {
        let dur = args.first().and_then(|a| finalize_target(a, false));
        return Some(DerivedAction {
            kind: ActivityKind::WaitCommand,
            target: dur,
            detail: None,
            ..Default::default()
        });
    }

    // Default `Run`: program + first non-flag subcommand (never full command line).
    let sub = args.iter().find(|a| !a.starts_with('-'));
    let label = match sub {
        Some(sub) => {
            let clean_sub = if sub.contains('/') {
                path_short(sub)
            } else {
                sub.clone()
            };
            format!("{prog} {clean_sub}")
        }
        None => prog.to_owned(),
    };
    Some(DerivedAction {
        kind: ActivityKind::Run,
        target: finalize_target(&label, false),
        detail: None,
        ..Default::default()
    })
}

fn extract_package_or_filter(args: &[String]) -> Option<String> {
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if matches!(
            a.as_str(),
            "-p" | "--package" | "-scheme" | "--scheme" | "--filter" | "-k" | "-t" | "--target"
        ) && let Some(val) = args.get(i + 1)
        {
            return finalize_target(val, false);
        }
        if let Some(val) = a
            .strip_prefix("--package=")
            .or_else(|| a.strip_prefix("--filter="))
            .or_else(|| a.strip_prefix("--scheme="))
        {
            return finalize_target(val, false);
        }
        i += 1;
    }
    args.iter()
        .find(|a| !a.starts_with('-') && a.as_str() != "--")
        .and_then(|a| finalize_target(&path_short(a), false))
}

fn classify_test_or_build(prog: &str, args: &[String]) -> Option<DerivedAction> {
    let sub = args.first().map(String::as_str).unwrap_or_default();
    let rest = if args.len() > 1 { &args[1..] } else { &[] };

    match prog {
        "cargo" => match sub {
            "clean" => Some(DerivedAction {
                kind: ActivityKind::DeleteClean,
                target: extract_package_or_filter(rest).or_else(|| Some("cargo target".into())),
                detail: None,
                ..Default::default()
            }),
            "test" | "nextest" => Some(DerivedAction {
                kind: ActivityKind::Test,
                target: extract_package_or_filter(rest).or_else(|| Some("cargo".into())),
                detail: None,
                ..Default::default()
            }),
            "build" | "check" | "clippy" | "rustc" => Some(DerivedAction {
                kind: ActivityKind::Build,
                target: extract_package_or_filter(rest).or_else(|| Some("cargo".into())),
                detail: None,
                ..Default::default()
            }),
            _ => None,
        },
        "pytest" | "jest" | "vitest" | "mocha" => Some(DerivedAction {
            kind: ActivityKind::Test,
            target: extract_package_or_filter(args).or_else(|| Some(prog.to_owned())),
            detail: None,
            ..Default::default()
        }),
        "go" | "swift" | "dotnet" | "bun" | "npm" | "pnpm" | "yarn" => match sub {
            "test" => Some(DerivedAction {
                kind: ActivityKind::Test,
                target: extract_package_or_filter(rest).or_else(|| Some(prog.to_owned())),
                detail: None,
                ..Default::default()
            }),
            "build" | "compile" => Some(DerivedAction {
                kind: ActivityKind::Build,
                target: extract_package_or_filter(rest).or_else(|| Some(prog.to_owned())),
                detail: None,
                ..Default::default()
            }),
            "run" => match rest.first().map(String::as_str) {
                Some(script) if script.contains("test") => Some(DerivedAction {
                    kind: ActivityKind::Test,
                    target: extract_package_or_filter(&rest[1..])
                        .or_else(|| finalize_target(script, false)),
                    detail: None,
                    ..Default::default()
                }),
                Some(script) if script.contains("build") || script == "typecheck" => {
                    Some(DerivedAction {
                        kind: ActivityKind::Build,
                        target: extract_package_or_filter(&rest[1..])
                            .or_else(|| finalize_target(script, false)),
                        detail: None,
                        ..Default::default()
                    })
                }
                _ => None,
            },
            _ => None,
        },
        "xcodebuild" => {
            let is_test = args
                .iter()
                .any(|a| a == "test" || a == "test-without-building");
            let scheme = extract_package_or_filter(args).or_else(|| Some("xcodebuild".into()));
            Some(DerivedAction {
                kind: if is_test {
                    ActivityKind::Test
                } else {
                    ActivityKind::Build
                },
                target: scheme,
                detail: None,
                ..Default::default()
            })
        }
        "gradle" | "gradlew" => {
            let task = args
                .iter()
                .find(|a| !a.starts_with('-'))
                .map(String::as_str)
                .unwrap_or_default();
            let lower = task.to_ascii_lowercase();
            if lower.contains("test") {
                Some(DerivedAction {
                    kind: ActivityKind::Test,
                    target: finalize_target(task, false),
                    detail: None,
                    ..Default::default()
                })
            } else if lower.contains("clean") {
                Some(DerivedAction {
                    kind: ActivityKind::DeleteClean,
                    target: finalize_target(task, false),
                    detail: None,
                    ..Default::default()
                })
            } else {
                Some(DerivedAction {
                    kind: ActivityKind::Build,
                    target: (!task.is_empty())
                        .then(|| finalize_target(task, false))
                        .flatten()
                        .or_else(|| Some("gradle".into())),
                    detail: None,
                    ..Default::default()
                })
            }
        }
        "make" | "cmake" | "ninja" | "tsc" => Some(DerivedAction {
            kind: ActivityKind::Build,
            target: extract_package_or_filter(args).or_else(|| Some(prog.to_owned())),
            detail: None,
            ..Default::default()
        }),
        _ => None,
    }
}

fn classify_install(prog: &str, args: &[String]) -> Option<DerivedAction> {
    let sub = args.first().map(String::as_str).unwrap_or_default();
    let is_install = match prog {
        "npm" | "pnpm" | "yarn" | "bun" => matches!(sub, "install" | "i" | "add" | "ci"),
        "pip" | "pip3" => sub == "install",
        "uv" => {
            matches!(sub, "add" | "sync")
                || (sub == "pip" && args.get(1).map(String::as_str) == Some("install"))
        }
        "brew" => matches!(sub, "install" | "upgrade" | "reinstall"),
        "cargo" => matches!(sub, "add" | "install"),
        "apt" | "apt-get" | "dnf" | "pacman" | "apk" => matches!(sub, "install" | "add"),
        _ => false,
    };
    if !is_install {
        return None;
    }
    let skip = if prog == "uv" && sub == "pip" { 2 } else { 1 };
    let pkg = args
        .iter()
        .skip(skip)
        .find(|a| !a.starts_with('-'))
        .and_then(|s| finalize_target(s, false))
        .or_else(|| Some(prog.to_owned()));
    Some(DerivedAction {
        kind: ActivityKind::Install,
        target: pkg,
        detail: None,
        ..Default::default()
    })
}

fn classify_shell_command(raw_cmd: &str, initial_cwd: Option<&str>) -> DerivedAction {
    let mut cwd = initial_cwd.map(str::to_owned);
    let segments = split_shell_chain(raw_cmd);
    let mut best: Option<DerivedAction> = None;

    for segment in segments {
        // Track `cd <dir>` across `&&` chain for cleaner relative paths.
        let seg_words = shell_words(&segment);
        if seg_words.first().map(String::as_str) == Some("cd")
            && let Some(dir) = seg_words.get(1)
        {
            cwd = Some(dir.clone());
            continue;
        }
        // Unwrap top-level `bash -lc '...'` / `sh -c '...'` into inner segments.
        if let Some(inner) = unwrap_shell_dash_c(&segment) {
            let derived = classify_shell_command(&inner, cwd.as_deref());
            if best
                .as_ref()
                .is_none_or(|cur| derived.kind.significance() > cur.kind.significance())
            {
                best = Some(derived);
            }
            continue;
        }

        let pipes = split_shell_pipes(&segment);
        let stage_action = if pipes.len() > 1 {
            classify_pipe_chain(&pipes, cwd.as_deref())
        } else {
            classify_single_stage(&segment, cwd.as_deref())
        };
        if let Some(action) = stage_action
            && best
                .as_ref()
                .is_none_or(|cur| action.kind.significance() > cur.kind.significance())
        {
            best = Some(action);
        }
    }

    best.unwrap_or(DerivedAction {
        kind: ActivityKind::Run,
        target: None,
        detail: None,
        ..Default::default()
    })
}

fn unwrap_shell_dash_c(segment: &str) -> Option<String> {
    let tokens = unwrap_stage(segment);
    let prog = tokens.first()?.rsplit('/').next().unwrap_or("");
    if !matches!(prog, "bash" | "sh" | "zsh" | "dash") {
        return None;
    }
    let c_idx = tokens
        .iter()
        .enumerate()
        .skip(1)
        .find(|(_, t)| {
            matches!(
                t.as_str(),
                "-c" | "-lc" | "-cl" | "-ec" | "-ce" | "-lec" | "-lce"
            )
        })
        .map(|(i, _)| i)?;
    tokens.get(c_idx + 1).cloned()
}

fn classify_pipe_chain(pipes: &[String], cwd: Option<&str>) -> Option<DerivedAction> {
    let first = classify_single_stage(&pipes[0], cwd);
    // Special case: `<logs command> | grep/rg <pattern>` -> `Logs` + `detail = "筛选 <pattern>"`
    if let Some(mut log_action) = first.clone().filter(|a| a.kind == ActivityKind::Logs) {
        for stage in &pipes[1..] {
            let tokens = unwrap_stage(stage);
            let prog = tokens
                .first()
                .map(|s| s.rsplit('/').next().unwrap_or(s.as_str()))
                .unwrap_or_default();
            if matches!(prog, "grep" | "egrep" | "fgrep" | "rg") {
                let args = strip_shell_secret_args(prog, &tokens[1..]);
                let (pattern, _, _) = parse_grep_args(&args, cwd);
                if let Some(pat) = pattern {
                    log_action.detail = format_filter_detail(&pat);
                    break;
                }
            }
        }
        return Some(log_action);
    }

    // If subsequent stages are just formatters/pagers, keep the first stage.
    let mut best = first;
    for stage in &pipes[1..] {
        let tokens = unwrap_stage(stage);
        let prog = tokens
            .first()
            .map(|s| s.rsplit('/').next().unwrap_or(s.as_str()))
            .unwrap_or_default();
        if matches!(
            prog,
            "head"
                | "tail"
                | "sed"
                | "awk"
                | "jq"
                | "wc"
                | "sort"
                | "uniq"
                | "cut"
                | "tr"
                | "tee"
                | "less"
                | "cat"
                | "xargs"
        ) {
            continue;
        }
        if let Some(action) = classify_single_stage(stage, cwd)
            && best
                .as_ref()
                .is_none_or(|cur| action.kind.significance() > cur.kind.significance())
        {
            best = Some(action);
        }
    }
    best
}

// --- Patch / diff / file tools ----------------------------------------------

fn count_edit_diff(old: &str, new: &str) -> Option<ToolDetail> {
    let old_lines: Vec<&str> = old.lines().collect();
    let new_lines: Vec<&str> = new.lines().collect();
    let mut prefix = 0;
    while prefix < old_lines.len().min(new_lines.len()) && old_lines[prefix] == new_lines[prefix] {
        prefix += 1;
    }
    let mut suffix = 0;
    while suffix < (old_lines.len() - prefix).min(new_lines.len() - prefix)
        && old_lines[old_lines.len() - 1 - suffix] == new_lines[new_lines.len() - 1 - suffix]
    {
        suffix += 1;
    }
    let removed = old_lines.len().saturating_sub(prefix + suffix);
    let added = new_lines.len().saturating_sub(prefix + suffix);
    format_diff_stat(added, removed)
}

fn format_diff_stat(added: usize, removed: usize) -> Option<ToolDetail> {
    if added == 0 && removed == 0 {
        None
    } else {
        Some(ToolDetail::DiffStat {
            added: added.min(u32::MAX as usize) as u32,
            removed: removed.min(u32::MAX as usize) as u32,
        })
    }
}

fn parse_apply_patch_text(patch: &str, cwd: Option<&str>) -> DerivedAction {
    let mut files = Vec::new();
    let mut kinds = Vec::new();
    let mut added = 0usize;
    let mut removed = 0usize;

    for line in patch.lines() {
        if let Some(path) = line.strip_prefix("*** Update File:") {
            files.push(path.trim().to_owned());
            kinds.push("update");
        } else if let Some(path) = line.strip_prefix("*** Add File:") {
            files.push(path.trim().to_owned());
            kinds.push("add");
        } else if let Some(path) = line.strip_prefix("*** Delete File:") {
            files.push(path.trim().to_owned());
            kinds.push("delete");
        } else if line.starts_with('+') && !line.starts_with("+++") {
            added += 1;
        } else if line.starts_with('-') && !line.starts_with("---") {
            removed += 1;
        }
    }

    let kind = if files.len() == 1 {
        match kinds.first().copied() {
            Some("add") => ActivityKind::Create,
            Some("delete") => ActivityKind::DeleteClean,
            _ => ActivityKind::Edit,
        }
    } else {
        ActivityKind::Edit
    };

    let parts = format_file_list(&files, cwd, None);
    DerivedAction {
        kind,
        target: parts.target,
        extra_target: parts.extra_target,
        target_total: parts.target_total,
        detail: format_diff_stat(added, removed),
        step_total: 0,
    }
}

fn parse_patch_or_changes(args: &Value, raw: &str, cwd: Option<&str>) -> DerivedAction {
    // 1. Deferred `_kite_patch` preview from host (`history.ts` > 768 B).
    if let Some(patch_meta) = args.get("_kite_patch").and_then(Value::as_object)
        && let Some(entries) = patch_meta.get("files").and_then(Value::as_array)
    {
        let mut files = Vec::new();
        let mut kinds = Vec::new();
        let mut added = 0usize;
        let mut removed = 0usize;
        for entry in entries {
            if let Some(path) = entry["path"].as_str() {
                files.push(path.to_owned());
            }
            if let Some(k) = entry["kind"].as_str() {
                kinds.push(k);
            }
            added += entry["added"].as_u64().unwrap_or(0) as usize;
            removed += entry["removed"].as_u64().unwrap_or(0) as usize;
        }
        let total = patch_meta
            .get("total")
            .and_then(Value::as_u64)
            .map(|n| n as usize);
        let kind = if total.unwrap_or(files.len()) == 1 {
            match kinds.first().copied() {
                Some("add") => ActivityKind::Create,
                Some("delete") => ActivityKind::DeleteClean,
                _ => ActivityKind::Edit,
            }
        } else {
            ActivityKind::Edit
        };
        let parts = format_file_list(&files, cwd, total);
        return DerivedAction {
            kind,
            target: parts.target,
            extra_target: parts.extra_target,
            target_total: parts.target_total,
            detail: format_diff_stat(added, removed),
            step_total: 0,
        };
    }

    // 2. Codex `fileChange` `{ changes: [{ path, kind?, diff?, added?, removed? }] }`.
    if let Some(changes) = args.get("changes").and_then(Value::as_array) {
        let mut files = Vec::new();
        let mut kinds = Vec::new();
        let mut added = 0usize;
        let mut removed = 0usize;
        for change in changes {
            if let Some(path) = change["path"].as_str() {
                files.push(path.to_owned());
            }
            if let Some(k) = change["kind"].as_str() {
                kinds.push(k);
            } else if let Some(k) = change["kind"]["type"].as_str() {
                kinds.push(k);
            }
            if let Some(diff) = change["diff"].as_str() {
                for line in diff.lines() {
                    if line.starts_with('+') && !line.starts_with("+++") {
                        added += 1;
                    } else if line.starts_with('-') && !line.starts_with("---") {
                        removed += 1;
                    }
                }
            } else {
                added += change["added"].as_u64().unwrap_or(0) as usize;
                removed += change["removed"].as_u64().unwrap_or(0) as usize;
            }
        }
        let kind = if files.len() == 1 {
            match kinds.first().copied() {
                Some("add" | "create") => ActivityKind::Create,
                Some("delete") => ActivityKind::DeleteClean,
                _ => ActivityKind::Edit,
            }
        } else {
            ActivityKind::Edit
        };
        let parts = format_file_list(&files, cwd, None);
        return DerivedAction {
            kind,
            target: parts.target,
            extra_target: parts.extra_target,
            target_total: parts.target_total,
            detail: format_diff_stat(added, removed),
            step_total: 0,
        };
    }

    // 3. Raw `apply_patch` text (either directly in `arguments` or in `input`/`patch`).
    let text = args["patch"]
        .as_str()
        .or_else(|| args["input"].as_str())
        .unwrap_or(raw);
    if text.contains("*** ") {
        return parse_apply_patch_text(text, cwd);
    }

    DerivedAction {
        kind: ActivityKind::Edit,
        target: extract_path_target(args, cwd),
        detail: None,
        ..Default::default()
    }
}

fn extract_path_target(args: &Value, cwd: Option<&str>) -> Option<String> {
    extract_path_targets(args, cwd).target
}

fn extract_path_targets(args: &Value, cwd: Option<&str>) -> TargetParts {
    for key in [
        "file_path",
        "path",
        "Path",
        "TargetFile",
        "AbsolutePath",
        "directory",
        "dir",
        "SearchDirectory",
        "DirectoryPath",
    ] {
        if let Some(p) = args[key].as_str().filter(|s| !s.trim().is_empty()) {
            return TargetParts {
                target: format_path_target(p, cwd),
                extra_target: None,
                target_total: 1,
            };
        }
    }
    for key in ["paths", "files"] {
        if let Some(arr) = args[key].as_array() {
            let paths: Vec<String> = arr
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            let parts = format_file_list(&paths, cwd, None);
            if parts.target.is_some() {
                return parts;
            }
        }
    }
    TargetParts::default()
}

// --- JS code mode (`exec` / `functions.exec`) full-script scanner -----------

fn script_leading_comment(script: &str) -> Option<String> {
    for raw_line in script.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with("// @exec:") || line.starts_with("#!") {
            continue;
        }
        if let Some(rest) = line.strip_prefix("//") {
            let text = rest
                .trim()
                .strip_prefix("Purpose:")
                .or_else(|| rest.trim().strip_prefix("purpose:"))
                .unwrap_or(rest)
                .trim();
            return (!text.is_empty()).then(|| text.to_owned());
        }
        if let Some(rest) = line.strip_prefix("/*") {
            let text = rest
                .split("*/")
                .next()
                .unwrap_or(rest)
                .trim()
                .trim_start_matches('*')
                .trim();
            let text = text
                .strip_prefix("Purpose:")
                .or_else(|| text.strip_prefix("purpose:"))
                .unwrap_or(text)
                .trim();
            return (!text.is_empty()).then(|| text.to_owned());
        }
        if let Some(rest) = line.strip_prefix('#') {
            let text = rest
                .trim()
                .strip_prefix("Purpose:")
                .or_else(|| rest.trim().strip_prefix("purpose:"))
                .unwrap_or(rest)
                .trim();
            return (!text.is_empty()).then(|| text.to_owned());
        }
        // First non-blank, non-comment line reached.
        return None;
    }
    None
}

#[derive(Clone, Debug)]
struct ExecInnerCall {
    tool: String,
    first_string_arg: Option<String>,
    cmd_arg: Option<String>,
}

/// Extract a string literal (single, double, or backtick template literal head before `${`)
/// starting at the first character of `s`.
fn parse_js_string_literal(s: &str) -> Option<String> {
    let mut chars = s.chars();
    let quote = chars.next()?;
    if !matches!(quote, '"' | '\'' | '`') {
        return None;
    }
    let mut out = String::new();
    let mut escaped = false;
    while let Some(ch) = chars.next() {
        if escaped {
            match ch {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                'r' => out.push('\r'),
                other => out.push(other),
            }
            escaped = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            continue;
        }
        if ch == quote {
            return Some(out);
        }
        if quote == '`' && ch == '$' && chars.as_str().starts_with('{') {
            // Template literal head before interpolation.
            return (!out.trim().is_empty()).then_some(out);
        }
        out.push(ch);
        if out.len() >= 1024 {
            return Some(out);
        }
    }
    (!out.trim().is_empty()).then_some(out)
}

/// Scan the entire JS script (no 512 B truncation) for every `tools.<name>(...)` invocation.
fn scan_exec_script_calls(script: &str) -> Vec<ExecInnerCall> {
    let mut calls = Vec::new();
    let bytes = script.as_bytes();
    let needle = b"tools.";
    let mut pos = 0;

    while pos + needle.len() < bytes.len() {
        let Some(rel) = script[pos..].find("tools.") else {
            break;
        };
        let tools_start = pos + rel;
        let start = tools_start + needle.len();
        // Ensure `tools.` is not preceded by an identifier character (UTF-8 safe, B-3).
        if let Some(prev) = script[..tools_start].chars().next_back()
            && (prev.is_ascii_alphanumeric() || prev == '_' || prev == '$')
        {
            pos = start;
            continue;
        }
        let name_end = script[start..]
            .find(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '_' | '.')))
            .map(|i| start + i)
            .unwrap_or(script.len());
        let tool_name = &script[start..name_end];
        let after_name = script[name_end..].trim_start();
        if tool_name.is_empty() || !after_name.starts_with('(') {
            pos = if name_end > start {
                name_end
            } else {
                // Advance by one full UTF-8 character so non-ASCII identifiers never panic (B-3).
                script[start..]
                    .chars()
                    .next()
                    .map(|c| start + c.len_utf8())
                    .unwrap_or(script.len())
            };
            continue;
        }
        let args_slice = after_name[1..].trim_start();
        let window_len = args_slice.floor_char_boundary(args_slice.len().min(2048));
        let args_window = &args_slice[..window_len];

        let mut cmd_arg = None;
        let mut first_string_arg = None;

        if args_window.starts_with(['"', '\'', '`']) {
            first_string_arg = parse_js_string_literal(args_window);
        } else if args_window.starts_with('{') {
            // Search inside object literal for key: "value" pairs.
            for key in [
                "cmd",
                "command",
                "CommandLine",
                "file_path",
                "path",
                "Path",
                "pattern",
                "query",
                "url",
                "title",
                "label",
            ] {
                if let Some(val) = extract_js_object_string_field(args_window, key) {
                    if matches!(key, "cmd" | "command" | "CommandLine") {
                        cmd_arg = Some(val.clone());
                    }
                    if first_string_arg.is_none() {
                        first_string_arg = Some(val);
                    }
                    if cmd_arg.is_some() {
                        break;
                    }
                }
            }
        }

        calls.push(ExecInnerCall {
            tool: tool_name.to_owned(),
            first_string_arg,
            cmd_arg,
        });
        pos = if name_end > start {
            name_end
        } else {
            script[start..]
                .chars()
                .next()
                .map(|c| start + c.len_utf8())
                .unwrap_or(script.len())
        };
        if calls.len() >= 64 {
            break;
        }
    }
    calls
}

fn extract_js_object_string_field(obj: &str, key: &str) -> Option<String> {
    let mut search_from = 0;
    while let Some(idx) = obj[search_from..].find(key) {
        let abs = search_from + idx;
        // Ensure word boundary before key (UTF-8 safe, B-3).
        if let Some(prev) = obj[..abs].chars().next_back()
            && (prev.is_ascii_alphanumeric() || prev == '_')
        {
            search_from = abs + key.len();
            continue;
        }
        let mut rest = &obj[abs + key.len()..];
        // Optional closing quote around key name.
        if rest.starts_with('"') || rest.starts_with('\'') {
            rest = &rest[1..];
        }
        rest = rest.trim_start();
        if let Some(after_colon) = rest.strip_prefix(':') {
            let val_start = after_colon.trim_start();
            if let Some(s) = parse_js_string_literal(val_start) {
                return Some(s);
            }
        }
        search_from = abs + key.len();
    }
    None
}

fn is_title_tool_name(name: &str) -> bool {
    let clean = name.trim();
    let lower = clean.to_ascii_lowercase();
    lower == "kite_session_title"
        || lower.ends_with("__kite_session_title")
        || lower.ends_with("_kite_session_title")
        || lower == "mcp_kite_acp_kite_session_title"
        || lower == "kite_acp_kite_session_title"
}

fn derive_exec_script(args: &Value, raw_script: &str, cwd: Option<&str>) -> (DerivedAction, bool) {
    // Prefer host-extracted `_kite_exec_calls` when deferred, or scan full script.
    let mut inner_calls: Vec<ExecInnerCall> = if let Some(arr) =
        args.get("_kite_exec_calls").and_then(Value::as_array)
        && !arr.is_empty()
    {
        arr.iter()
            .filter_map(|v| {
                let tool = v["tool"].as_str()?.to_owned();
                let first = v["firstStringArg"].as_str().map(str::to_owned);
                let is_cmd = matches!(
                    tool.rsplit("__").next().unwrap_or(&tool),
                    "exec_command" | "Bash" | "bash" | "run_command" | "shell_command" | "shell"
                );
                Some(ExecInnerCall {
                    tool,
                    cmd_arg: is_cmd.then(|| first.clone()).flatten(),
                    first_string_arg: first,
                })
            })
            .collect()
    } else {
        scan_exec_script_calls(raw_script)
    };

    if !inner_calls.is_empty() && inner_calls.iter().all(|c| is_title_tool_name(&c.tool)) {
        return (
            DerivedAction {
                kind: ActivityKind::Other,
                target: None,
                detail: None,
                ..Default::default()
            },
            true,
        );
    }

    // Drop hidden metadata calls when mixed with real work.
    inner_calls.retain(|c| !is_title_tool_name(&c.tool));

    if inner_calls.is_empty() {
        return (
            DerivedAction {
                kind: ActivityKind::Script,
                target: None,
                detail: None,
                ..Default::default()
            },
            false,
        );
    }

    let mapped: Vec<DerivedAction> = inner_calls
        .iter()
        .map(|call| {
            let synthetic_args = if let Some(cmd) = &call.cmd_arg {
                serde_json::json!({ "cmd": cmd }).to_string()
            } else if let Some(arg) = &call.first_string_arg {
                if call.tool.contains("apply_patch") {
                    arg.clone()
                } else if call.tool.contains("web") {
                    if arg.contains("://") {
                        serde_json::json!({ "url": arg }).to_string()
                    } else {
                        serde_json::json!({ "query": arg }).to_string()
                    }
                } else if call.tool.contains("grep") || call.tool.contains("search") {
                    serde_json::json!({ "pattern": arg }).to_string()
                } else {
                    serde_json::json!({ "path": arg }).to_string()
                }
            } else {
                "{}".into()
            };
            let synthetic = Tool {
                name: call.tool.clone(),
                arguments: synthetic_args,
                ..Default::default()
            };
            let act = derive_tool_activity_inner(&synthetic, cwd);
            DerivedAction {
                kind: act.kind,
                target: act.target,
                extra_target: act.extra_target,
                target_total: act.target_total,
                detail: act.detail,
                step_total: act.step_total,
            }
        })
        .collect();

    if mapped.len() == 1 {
        return (mapped.into_iter().next().unwrap(), false);
    }

    // Check if all mapped calls share the same ActivityKind.
    let first_kind = mapped[0].kind;
    let all_same = mapped.iter().all(|m| m.kind == first_kind);
    let count = mapped.len().min(u32::MAX as usize) as u32;
    if all_same {
        if matches!(
            first_kind,
            ActivityKind::Read | ActivityKind::Edit | ActivityKind::Create
        ) {
            let mut unique = Vec::new();
            for m in &mapped {
                if let Some(t) = &m.target
                    && !unique.contains(t)
                {
                    unique.push(t.clone());
                }
            }
            let extra_target = unique.get(1).cloned();
            return (
                DerivedAction {
                    kind: first_kind,
                    target: unique.into_iter().next(),
                    extra_target,
                    target_total: count,
                    detail: None,
                    step_total: 0,
                },
                false,
            );
        }
        let first_target = mapped.iter().find_map(|m| m.target.clone());
        return (
            DerivedAction {
                kind: first_kind,
                target: first_target,
                extra_target: None,
                target_total: 0,
                detail: None,
                step_total: count,
            },
            false,
        );
    }

    // Mixed kinds: pick the most significant non-wait call + structured `step_total`.
    let best = mapped
        .into_iter()
        .max_by_key(|m| m.kind.significance())
        .unwrap();
    (
        DerivedAction {
            kind: best.kind,
            target: best.target,
            extra_target: best.extra_target,
            target_total: best.target_total,
            detail: best.detail,
            step_total: count,
        },
        false,
    )
}

// --- MCP humanization -------------------------------------------------------

fn humanize_identifier(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_sep = true;
    for ch in raw.chars() {
        if matches!(ch, '_' | '-' | '.') {
            if !prev_sep {
                out.push(' ');
                prev_sep = true;
            }
        } else {
            out.push(ch);
            prev_sep = false;
        }
    }
    out.trim().to_owned()
}

fn parse_mcp_name(name: &str, args: &Value) -> Option<(Option<String>, String)> {
    if let Some(rest) = name.strip_prefix("mcp__") {
        let mut parts = rest.splitn(2, "__");
        let server = parts.next().unwrap_or_default();
        let tool = parts.next().unwrap_or_default();
        if !server.is_empty() && !tool.is_empty() {
            return Some((Some(server.to_owned()), tool.to_owned()));
        }
    }
    if let Some(rest) = name.strip_prefix("Run mcp_") {
        let server = args["ServerName"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let tool = args["ToolName"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        if let (Some(s), Some(t)) = (server, tool) {
            return Some((Some(s), t));
        }
        if let Some((s, t)) = rest.split_once('_') {
            return Some((Some(s.to_owned()), t.to_owned()));
        }
        return Some((None, rest.to_owned()));
    }
    if let Some((prefix, rest)) = name.split_at_checked("MCP Tool ".len())
        && prefix.eq_ignore_ascii_case("MCP Tool ")
    {
        let server = args["ServerName"]
            .as_str()
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        let tool = if rest.eq_ignore_ascii_case("result") || rest.trim().is_empty() {
            args["ToolName"].as_str().unwrap_or_default().to_owned()
        } else {
            rest.trim().to_owned()
        };
        if !tool.is_empty() {
            return Some((server, tool));
        }
    }
    None
}

fn mcp_first_arg(args: &Value) -> Option<ToolDetail> {
    let inner = args.get("Arguments").unwrap_or(args);
    for key in ["path", "Path", "file_path"] {
        if let Some(v) = inner[key].as_str().filter(|s| !s.trim().is_empty())
            && let Some(p) = format_path_target(v, None)
        {
            return Some(ToolDetail::Directory { path: p });
        }
    }
    for key in ["query", "Query"] {
        if let Some(v) = inner[key].as_str().filter(|s| !s.trim().is_empty())
            && let Some(p) = finalize_detail(v)
        {
            return Some(ToolDetail::Filter { pattern: p });
        }
    }
    None
}

// --- ACP metadata helpers ---------------------------------------------------

fn map_acp_kind(kind: &str) -> Option<(ActivityKind, bool)> {
    match kind.trim().to_ascii_lowercase().as_str() {
        "think" => Some((ActivityKind::Other, true)), // Reasoning, hidden per #24
        "read" => Some((ActivityKind::Read, false)),
        "edit" | "move" => Some((ActivityKind::Edit, false)),
        "delete" => Some((ActivityKind::DeleteClean, false)),
        "search" => Some((ActivityKind::Search, false)),
        "execute" => Some((ActivityKind::Run, false)),
        "fetch" => Some((ActivityKind::WebRead, false)),
        "switch_mode" => Some((ActivityKind::SwitchMode, false)),
        _ => None,
    }
}

/// Detect auto-generated ACP labels like `"Edit README.md"` / `"Read src/foo.rs"`
/// that duplicate `<kind> + <location>` so clients render the localized template instead
/// of hardcoding English `"Edit README.md"` in `intent`.
fn acp_title_is_generic_verb_target(title: &str, kind: Option<&str>, target: Option<&str>) -> bool {
    let trimmed = title.trim();
    let Some(target) = target else {
        return false;
    };
    let lower = trimmed.to_ascii_lowercase();
    let target_lower = target.to_ascii_lowercase();
    if lower == target_lower {
        return true;
    }
    let Some(kind) = kind else {
        return false;
    };
    let prefixes: &[&str] = match kind.trim().to_ascii_lowercase().as_str() {
        "read" => &["read ", "view ", "open "],
        "edit" | "move" => &["edit ", "update ", "write ", "modify ", "patch ", "move "],
        "delete" => &["delete ", "remove ", "clean "],
        "search" => &["search ", "grep ", "find ", "glob "],
        "fetch" => &["fetch ", "read ", "open "],
        _ => &[],
    };
    prefixes.iter().any(|p| {
        lower.strip_prefix(p).is_some_and(|rest| {
            let r = rest.trim();
            r == target_lower || path_short(r).to_ascii_lowercase() == target_lower
        })
    })
}

// --- Plan / TodoWrite helpers -----------------------------------------------

fn extract_active_plan_item(args: &Value) -> Option<String> {
    let items = args["todos"]
        .as_array()
        .or_else(|| args["plan"].as_array())?;
    let active = items
        .iter()
        .find(|item| item["status"].as_str() == Some("in_progress"))
        .or_else(|| {
            items
                .iter()
                .find(|item| item["status"].as_str() == Some("pending"))
        })?;
    let text = active["activeForm"]
        .as_str()
        .or_else(|| active["active_form"].as_str())
        .or_else(|| active["content"].as_str())
        .or_else(|| active["step"].as_str())?
        .trim();
    if text.is_empty() {
        return None;
    }
    finalize_target(text, false)
}

fn extract_active_todo_form(args: &Value) -> Option<String> {
    let items = args["todos"]
        .as_array()
        .or_else(|| args["plan"].as_array())?;
    let active = items
        .iter()
        .find(|item| item["status"].as_str() == Some("in_progress"))?;
    let text = active["activeForm"]
        .as_str()
        .or_else(|| active["active_form"].as_str())
        .or_else(|| active["content"].as_str())
        .or_else(|| active["step"].as_str())?
        .trim();
    finalize_intent(text, "", None)
}

// --- Single-tool derivation -------------------------------------------------

fn command_arg(args: &Value) -> Option<&str> {
    ["command", "cmd", "CommandLine"]
        .iter()
        .find_map(|key| args[key].as_str())
}

fn extract_cwd(args: &Value) -> Option<&str> {
    ["cwd", "workdir", "Cwd"]
        .iter()
        .find_map(|key| args[key].as_str())
        .filter(|s| !s.trim().is_empty())
}

struct PartialActivity {
    kind: ActivityKind,
    intent: Option<String>,
    target: Option<String>,
    extra_target: Option<String>,
    target_total: u32,
    detail: Option<ToolDetail>,
    step_total: u32,
    hidden: bool,
}

fn derive_tool_activity_inner(tool: &Tool, fallback_cwd: Option<&str>) -> PartialActivity {
    let args = serde_json::from_str::<Value>(&tool.arguments).unwrap_or_default();
    let cwd = extract_cwd(&args).or(fallback_cwd);
    let raw_name = tool.name.trim();
    let stripped_run = raw_name.strip_prefix("Run ").unwrap_or(raw_name);
    let short_name = stripped_run.rsplit("__").next().unwrap_or(stripped_run);
    let lower_short = short_name.to_ascii_lowercase();
    let lower_full = raw_name.to_ascii_lowercase();

    // 0. Hidden metadata calls: `kite_session_title` in all spellings, or ACP `kind == "think"`.
    if is_title_tool_name(raw_name)
        || is_title_tool_name(short_name)
        || args["ToolName"].as_str().is_some_and(is_title_tool_name)
    {
        return PartialActivity {
            kind: ActivityKind::Other,
            intent: None,
            target: None,
            extra_target: None,
            target_total: 0,
            detail: None,
            step_total: 0,
            hidden: true,
        };
    }
    if tool
        .kind
        .as_deref()
        .is_some_and(|k| k.eq_ignore_ascii_case("think"))
    {
        return PartialActivity {
            kind: ActivityKind::Other,
            intent: None,
            target: None,
            extra_target: None,
            target_total: 0,
            detail: None,
            step_total: 0,
            hidden: true,
        };
    }

    // 1. Identify tool family & derive (kind, target, detail, hidden).
    let is_cua_repl = matches!(
        lower_full.as_str(),
        "mcp__cua_repl__js" | "mcp__cua_repl.js" | "run mcp_cua_repl_js" | "cua_repl"
    ) || lower_full.starts_with("mcp__cua_repl__");
    let is_shell = !lower_full.starts_with("mcp__")
        && (matches!(
            stripped_run.to_ascii_lowercase().as_str(),
            "bash"
                | "exec_command"
                | "shell_command"
                | "shell"
                | "run_command"
                | "commandexecution"
        ) || (matches!(raw_name, "exec" | "functions.exec") && command_arg(&args).is_some()));
    let is_exec_script = !is_cua_repl && !is_shell && matches!(raw_name, "exec" | "functions.exec");
    let is_subagent_spawn = matches!(
        raw_name,
        "Task" | "Agent" | "kite_session_spawn" | "collabAgentToolCall"
    ) || lower_short == "kite_session_spawn";

    let mut hidden = false;
    let mut derived = if is_cua_repl {
        let url_or_page = args["url"]
            .as_str()
            .and_then(sanitize_url)
            .or_else(|| args["page"].as_str().map(str::to_owned));
        let code = args["code"].as_str().unwrap_or_default();
        let kind = if code.contains("screenshot") {
            ActivityKind::Screenshot
        } else if code.contains("desktop.") {
            ActivityKind::Desktop
        } else {
            ActivityKind::Browser
        };
        DerivedAction {
            kind,
            target: url_or_page.and_then(|u| finalize_target(&u, true)),
            detail: None,
            ..Default::default()
        }
    } else if is_shell {
        let cmd = command_arg(&args).unwrap_or(&tool.arguments);
        classify_shell_command(cmd, cwd)
    } else if is_exec_script {
        let script = args["code"]
            .as_str()
            .or_else(|| args["text"].as_str())
            .unwrap_or(&tool.arguments);
        let (act, is_hidden) = derive_exec_script(&args, script, cwd);
        hidden = is_hidden;
        act
    } else if let Some((server, mcp_tool)) = parse_mcp_name(raw_name, &args) {
        let mcp_lower = mcp_tool.to_ascii_lowercase();
        if is_title_tool_name(&mcp_tool) {
            hidden = true;
            DerivedAction {
                kind: ActivityKind::Other,
                target: None,
                detail: None,
                ..Default::default()
            }
        } else if mcp_lower == "desktop_screenshot" || mcp_lower.ends_with("screenshot") {
            DerivedAction {
                kind: ActivityKind::Screenshot,
                target: None,
                detail: None,
                ..Default::default()
            }
        } else if mcp_lower.starts_with("desktop_")
            || mcp_lower == "kite_kite_desktop"
            || mcp_lower == "kite_desktop"
        {
            DerivedAction {
                kind: ActivityKind::Desktop,
                target: finalize_target(&humanize_identifier(&mcp_tool), false),
                detail: mcp_first_arg(&args),
                ..Default::default()
            }
        } else if mcp_lower == "kite_session_spawn" {
            let label = args["label"]
                .as_str()
                .or_else(|| args["name"].as_str())
                .or_else(|| args["role"].as_str());
            DerivedAction {
                kind: ActivityKind::SubagentSpawn,
                target: label.and_then(|s| finalize_target(s, false)),
                detail: None,
                ..Default::default()
            }
        } else if mcp_lower == "kite_session_wait_any" {
            let parts = extract_wait_labels_from_args(&args);
            DerivedAction {
                kind: ActivityKind::SubagentWait,
                target: parts.target,
                extra_target: parts.extra_target,
                target_total: parts.target_total,
                ..Default::default()
            }
        } else if server.as_deref().is_some_and(|s| {
            matches!(
                s.to_ascii_lowercase().as_str(),
                "playwright" | "browser" | "cua_repl"
            )
        }) {
            let url = args["url"].as_str().and_then(sanitize_url);
            DerivedAction {
                kind: ActivityKind::Browser,
                target: url
                    .and_then(|u| finalize_target(&u, true))
                    .or_else(|| finalize_target(&humanize_identifier(&mcp_tool), false)),
                detail: None,
                ..Default::default()
            }
        } else if server
            .as_deref()
            .is_some_and(|s| matches!(s.to_ascii_lowercase().as_str(), "tactero" | "computer"))
        {
            DerivedAction {
                kind: ActivityKind::Desktop,
                target: finalize_target(&humanize_identifier(&mcp_tool), false),
                detail: None,
                ..Default::default()
            }
        } else if mcp_lower == "web__run" || server.as_deref() == Some("web") {
            derive_web_tool(&args, &mcp_lower)
        } else {
            let humanized_tool = humanize_identifier(&mcp_tool);
            let label = match server {
                Some(s) => format!("{s} · {humanized_tool}"),
                None => humanized_tool,
            };
            DerivedAction {
                kind: ActivityKind::Mcp,
                target: finalize_target(&label, false),
                detail: mcp_first_arg(&args),
                ..Default::default()
            }
        }
    } else if tool.computer {
        let action = args["action"].as_str();
        let kind = if action.is_some_and(|a| a.to_ascii_lowercase().contains("screenshot")) {
            ActivityKind::Screenshot
        } else if lower_full.contains("browser") || lower_full.contains("playwright") {
            ActivityKind::Browser
        } else {
            ActivityKind::Desktop
        };
        DerivedAction {
            kind,
            target: action.and_then(|a| finalize_target(&humanize_identifier(a), false)),
            detail: None,
            ..Default::default()
        }
    } else {
        match lower_short.as_str() {
            "read" | "read_file" | "view_file" | "view_file_outline" | "view_code_item" => {
                let parts = extract_path_targets(&args, cwd);
                DerivedAction {
                    kind: ActivityKind::Read,
                    target: parts.target,
                    extra_target: parts.extra_target,
                    target_total: parts.target_total,
                    ..Default::default()
                }
            }
            "write" | "write_file" | "write_to_file" | "create_file" => {
                let is_edit = args["Overwrite"].as_bool() == Some(true)
                    || args["Append"].as_bool() == Some(true);
                DerivedAction {
                    kind: if is_edit {
                        ActivityKind::Edit
                    } else {
                        ActivityKind::Create
                    },
                    target: extract_path_target(&args, cwd),
                    detail: None,
                    ..Default::default()
                }
            }
            "edit"
            | "multiedit"
            | "edit_file"
            | "replace_file_content"
            | "multi_replace_file_content" => {
                let detail = match (
                    args["old_string"]
                        .as_str()
                        .or_else(|| args["TargetContent"].as_str())
                        .or_else(|| args["Target"].as_str()),
                    args["new_string"]
                        .as_str()
                        .or_else(|| args["ReplacementContent"].as_str())
                        .or_else(|| args["Replacement"].as_str()),
                ) {
                    (Some(old), Some(new)) => count_edit_diff(old, new),
                    _ => None,
                };
                DerivedAction {
                    kind: ActivityKind::Edit,
                    target: extract_path_target(&args, cwd),
                    detail,
                    ..Default::default()
                }
            }
            "apply_patch" | "filechange" => parse_patch_or_changes(&args, &tool.arguments, cwd),
            "glob" | "grep" | "grep_search" | "find" | "find_by_name" | "code_search"
            | "search" => {
                let pat = args["pattern"]
                    .as_str()
                    .or_else(|| args["query"].as_str())
                    .or_else(|| args["Query"].as_str())
                    .or_else(|| args["Pattern"].as_str());
                let dir = args["path"]
                    .as_str()
                    .or_else(|| args["Path"].as_str())
                    .or_else(|| args["SearchDirectory"].as_str())
                    .or_else(|| args["DirectoryPath"].as_str())
                    .or_else(|| args["directory"].as_str())
                    .or_else(|| args["dir"].as_str());
                DerivedAction {
                    kind: ActivityKind::Search,
                    target: pat.and_then(|p| finalize_target(p, false)),
                    detail: dir.and_then(|d| format_dir_detail(d, cwd)),
                    ..Default::default()
                }
            }
            "ls" | "list_dir" | "list_directory" => DerivedAction {
                kind: ActivityKind::List,
                target: extract_path_target(&args, cwd),
                detail: None,
                ..Default::default()
            },
            "websearch" | "web_search" | "search_web" => derive_web_tool(&args, "search"),
            "webfetch" | "read_url_content" | "fetch" | "open_url" | "web_fetch" => {
                derive_web_tool(&args, "fetch")
            }
            "view_image" | "open_image" | "imageview" | "image_generation" | "imagegeneration" => {
                DerivedAction {
                    kind: ActivityKind::Image,
                    target: extract_path_target(&args, cwd),
                    detail: None,
                    ..Default::default()
                }
            }
            "update_plan" | "todowrite" => DerivedAction {
                kind: ActivityKind::Plan,
                target: extract_active_plan_item(&args),
                detail: None,
                ..Default::default()
            },
            "task" | "agent" | "kite_session_spawn" | "collabagenttoolcall" => {
                let label = args["label"]
                    .as_str()
                    .or_else(|| args["name"].as_str())
                    .or_else(|| args["subagent_type"].as_str())
                    .or_else(|| args["description"].as_str());
                DerivedAction {
                    kind: ActivityKind::SubagentSpawn,
                    target: label.and_then(|s| finalize_target(s, false)),
                    detail: None,
                    ..Default::default()
                }
            }
            "kite_session_wait_any" => {
                let parts = extract_wait_labels_from_args(&args);
                DerivedAction {
                    kind: ActivityKind::SubagentWait,
                    target: parts.target,
                    extra_target: parts.extra_target,
                    target_total: parts.target_total,
                    ..Default::default()
                }
            }
            "write_stdin" | "command_status" | "sleep" | "wait" => DerivedAction {
                kind: ActivityKind::WaitCommand,
                target: None,
                detail: None,
                ..Default::default()
            },
            "python" | "python3" => DerivedAction {
                kind: ActivityKind::Run,
                target: Some(short_name.to_owned()),
                detail: None,
                ..Default::default()
            },
            _ => DerivedAction {
                kind: ActivityKind::Other,
                target: None,
                detail: None,
                ..Default::default()
            },
        }
    };

    // 2. Apply ACP `locations` and `kind` refinements (`locations` + args win over `kind`).
    if derived.target.is_none() && !tool.locations.is_empty() {
        let parts = format_file_list(&tool.locations, cwd, None);
        derived.target = parts.target;
        derived.extra_target = parts.extra_target;
        derived.target_total = parts.target_total;
    }
    if let Some(acp_kind) = tool.kind.as_deref() {
        if acp_kind.eq_ignore_ascii_case("switch_mode") {
            derived.kind = ActivityKind::SwitchMode;
            derived.target = args["mode"]
                .as_str()
                .or(tool.title.as_deref())
                .and_then(|m| finalize_target(m, false));
            derived.extra_target = None;
            derived.target_total = 0;
        } else if derived.kind == ActivityKind::Other
            && let Some((mapped, is_hidden)) = map_acp_kind(acp_kind)
        {
            derived.kind = mapped;
            hidden |= is_hidden;
        }
    }

    // 3. Fallback target for unknown tools: never leave bare "使用工具" when name is known.
    if derived.kind == ActivityKind::Other
        && derived.target.is_none()
        && !raw_name.is_empty()
        && !raw_name.eq_ignore_ascii_case("tool")
    {
        let label = humanize_identifier(stripped_run);
        if !label.is_empty() && !label.eq_ignore_ascii_case("tool") {
            derived.target = finalize_target(&label, false);
        }
    }

    // 4. Precedence #1: Model-authored `intent`.
    let cmd_first_line = command_arg(&args).and_then(|c| c.trim().lines().next());
    let script_comment = if is_exec_script || matches!(lower_short.as_str(), "python" | "python3") {
        args["comment"].as_str().map(str::to_owned).or_else(|| {
            let s = args["code"]
                .as_str()
                .or_else(|| args["text"].as_str())
                .unwrap_or(&tool.arguments);
            script_leading_comment(s)
        })
    } else {
        None
    };

    let acp_title = tool.title.as_deref().filter(|t| {
        let trimmed = t.trim();
        !trimmed.is_empty()
            && !trimmed.eq_ignore_ascii_case(raw_name)
            && !acp_title_is_generic_verb_target(
                trimmed,
                tool.kind.as_deref(),
                derived.target.as_deref(),
            )
    });

    let candidates: [Option<&str>; 7] = [
        args["toolSummary"].as_str(),
        args["tool_summary"].as_str(),
        args["description"]
            .as_str()
            .filter(|_| is_shell || is_subagent_spawn),
        script_comment.as_deref(),
        args["title"].as_str().filter(|_| is_cua_repl),
        acp_title,
        args["toolAction"].as_str(),
    ];
    let intent = candidates
        .into_iter()
        .flatten()
        .find_map(|s| finalize_intent(s, raw_name, cmd_first_line));

    // Handle `write_stdin` with non-empty `chars` as `SendInput` (even without resolved origin).
    let is_send_input =
        lower_short == "write_stdin" && args["chars"].as_str().is_some_and(|c| !c.is_empty());
    let final_kind = if is_send_input {
        ActivityKind::SendInput
    } else {
        derived.kind
    };
    PartialActivity {
        kind: final_kind,
        intent,
        target: derived.target,
        extra_target: derived.extra_target,
        target_total: derived.target_total,
        detail: derived.detail,
        step_total: derived.step_total,
        hidden,
    }
}

fn derive_web_tool(args: &Value, hint: &str) -> DerivedAction {
    if let Some(url) = ["url", "Url", "uri"]
        .iter()
        .find_map(|k| args[k].as_str())
        .and_then(sanitize_url)
    {
        return DerivedAction {
            kind: ActivityKind::WebRead,
            target: finalize_target(&url, true),
            detail: None,
            ..Default::default()
        };
    }
    if let Some(q) = ["query", "Query", "q", "search_query"]
        .iter()
        .find_map(|k| args[k].as_str())
    {
        return DerivedAction {
            kind: ActivityKind::WebSearch,
            target: finalize_target(q, false),
            detail: None,
            ..Default::default()
        };
    }
    let kind = if hint.contains("fetch") || hint.contains("open") || hint.contains("read") {
        ActivityKind::WebRead
    } else {
        ActivityKind::WebSearch
    };
    DerivedAction {
        kind,
        target: None,
        detail: None,
        ..Default::default()
    }
}

fn extract_wait_labels_from_args(args: &Value) -> TargetParts {
    for key in ["labels", "targets", "names"] {
        if let Some(arr) = args[key].as_array() {
            let names: Vec<String> = arr
                .iter()
                .filter_map(|v| {
                    v.as_str()
                        .or_else(|| v["label"].as_str())
                        .or_else(|| v["name"].as_str())
                })
                .filter_map(|s| finalize_target(s, false))
                .collect();
            if !names.is_empty() {
                let total = names.len().min(u32::MAX as usize) as u32;
                let extra_target = names.get(1).cloned();
                return TargetParts {
                    target: Some(names[0].clone()),
                    extra_target,
                    target_total: total,
                };
            }
        }
    }
    TargetParts::default()
}

// --- Public single-tool API -------------------------------------------------

/// Derive activity for an isolated tool call (used for live `RuntimeState` and Swarm).
pub fn derive_tool_activity(tool: &Tool, phase: ToolPhase) -> ToolActivity {
    let partial = derive_tool_activity_inner(tool, None);
    ToolActivity {
        kind: partial.kind,
        intent: partial.intent,
        target: partial.target,
        extra_target: partial.extra_target,
        target_total: partial.target_total,
        detail: partial.detail,
        phase,
        waits_for: None,
        origin_kind: None,
        step_total: partial.step_total,
        hidden: partial.hidden,
    }
}

// --- Wait/poll correlation helpers ------------------------------------------

fn extract_wait_session_id(args: &Value) -> Option<String> {
    for key in [
        "session_id",
        "sessionId",
        "CommandId",
        "command_id",
        "task_id",
    ] {
        if let Some(s) = args[key].as_str().filter(|s| !s.trim().is_empty()) {
            return Some(s.trim().to_owned());
        }
        if let Some(n) = args[key].as_u64() {
            return Some(n.to_string());
        }
        if let Some(n) = args[key].as_i64() {
            return Some(n.to_string());
        }
    }
    None
}

fn output_matches_session_id(output: &str, sid: &str) -> bool {
    if output.is_empty() || sid.is_empty() {
        return false;
    }
    let lower = output.to_ascii_lowercase();
    let sid_lower = sid.to_ascii_lowercase();
    let patterns = [
        format!("session id {sid_lower}"),
        format!("session_id\":{sid_lower}"),
        format!("session_id\": {sid_lower}"),
        format!("session_id\":\"{sid_lower}\""),
        format!("session_id\": \"{sid_lower}\""),
        format!("session_id={sid_lower}"),
        format!("commandid: {sid_lower}"),
        format!("commandid\": \"{sid_lower}\""),
        format!("commandid\":\"{sid_lower}\""),
        format!("command_id\": \"{sid_lower}\""),
        format!("command_id\":\"{sid_lower}\""),
        format!("command_id={sid_lower}"),
        format!("task_id\": \"{sid_lower}\""),
        format!("task_id\":\"{sid_lower}\""),
    ];
    patterns.iter().any(|p| {
        lower.match_indices(p).any(|(idx, _)| {
            // Ensure numeric session IDs don't match prefixes like `session ID 7` inside `session ID 72`.
            let end = idx + p.len();
            if sid.bytes().all(|b| b.is_ascii_digit()) {
                !lower.as_bytes().get(end).is_some_and(u8::is_ascii_digit)
            } else {
                true
            }
        })
    })
}

/// Conversation-level pass deriving semantic activity for every tool item in `items`.
/// Resolves `waits_for` for wait/poll tools, child labels for `kite_session_wait_any`,
/// and authoritative `ToolPhase` (never guessing `Running` for finished turns).
pub fn project_tool_activities(items: &[Item], turn_active: bool) -> HashMap<String, ToolActivity> {
    let mut activities: HashMap<String, ToolActivity> = HashMap::new();

    // Find the start of the active trailing turn: any incomplete tool before a later
    // non-question user prompt, error item, or final assistant response is `Interrupted`.
    let active_turn_start = if turn_active {
        let mut boundary = 0usize;
        for (i, item) in items.iter().enumerate() {
            let is_turn_boundary = match item.role {
                Role::User => item.question_replies().next().is_none(),
                Role::Error => true,
                Role::Assistant => !item.intermediate,
                Role::Tool => false,
            };
            if is_turn_boundary {
                boundary = i + 1;
            }
        }
        Some(boundary)
    } else {
        None
    };

    // Track spawned subagent (item_id, optional label) by session id for `kite_session_wait_any` (B-14).
    let mut spawned_entries: HashMap<String, (String, Option<String>)> = HashMap::new();
    // Track earlier tool items in chronological order for wait/poll origin correlation.
    let mut prior_tools: Vec<(&str, &Tool, ToolActivity)> = Vec::new();

    for (idx, item) in items.iter().enumerate() {
        let Some(tool) = item.tool() else {
            continue;
        };
        let phase = if tool.failed {
            ToolPhase::Failed
        } else if tool.complete {
            ToolPhase::Completed
        } else if active_turn_start.is_some_and(|start| idx >= start) {
            ToolPhase::Running
        } else {
            ToolPhase::Interrupted
        };

        let mut activity = derive_tool_activity(tool, phase);
        let args = serde_json::from_str::<Value>(&tool.arguments).unwrap_or_default();
        let short = tool
            .name
            .strip_prefix("Run ")
            .unwrap_or(&tool.name)
            .rsplit("__")
            .next()
            .unwrap_or(&tool.name)
            .to_ascii_lowercase();

        // Register spawned subagent entries independently of whether label/intent exist (B-14).
        if activity.kind == ActivityKind::SubagentSpawn
            && let Ok(out_json) = serde_json::from_str::<Value>(&tool.output)
            && let Some(sid) = out_json["session_id"]
                .as_str()
                .or_else(|| out_json["sessionId"].as_str())
                .or_else(|| out_json["id"].as_str())
        {
            let label = activity.target.clone().or_else(|| activity.intent.clone());
            spawned_entries.insert(sid.to_owned(), (item.id.clone(), label));
        }

        // Correlate `write_stdin` / `command_status` back to their originating command call.
        if matches!(short.as_str(), "write_stdin" | "command_status") {
            let sid = extract_wait_session_id(&args);
            let origin = sid.as_deref().and_then(|sid| {
                prior_tools.iter().rev().find(|(_, prior_tool, prior_act)| {
                    !prior_act.kind.is_wait()
                        && prior_act.kind != ActivityKind::SendInput
                        && !prior_act.hidden
                        && output_matches_session_id(&prior_tool.output, sid)
                })
            });
            let has_stdin_input =
                short == "write_stdin" && args["chars"].as_str().is_some_and(|c| !c.is_empty());
            if has_stdin_input {
                // Non-empty `write_stdin` is real interactive input, NOT a foldable poll (B-14).
                activity.kind = ActivityKind::SendInput;
                activity.waits_for = None;
            }
            if let Some((origin_id, _, origin_act)) = origin {
                if !has_stdin_input {
                    activity.waits_for = Some((*origin_id).to_owned());
                }
                activity.origin_kind = Some(origin_act.kind);
                activity.target = origin_act
                    .target
                    .clone()
                    .or_else(|| origin_act.intent.clone());
                activity.extra_target = None;
                activity.target_total = 0;
            }
        } else if short == "kite_session_wait_any" {
            // Resolve child labels & spawn item ID from `session_ids`/`sessions`/`targets` (B-14).
            let mut resolved = Vec::new();
            let mut first_spawn_id: Option<String> = None;
            for key in ["session_ids", "sessionIds", "sessions", "targets"] {
                if let Some(arr) = args[key].as_array() {
                    for entry in arr {
                        if let Some(sid) = entry
                            .as_str()
                            .or_else(|| entry["session_id"].as_str())
                            .or_else(|| entry["sessionId"].as_str())
                            && let Some((spawn_id, label)) = spawned_entries.get(sid)
                        {
                            if first_spawn_id.is_none() {
                                first_spawn_id = Some(spawn_id.clone());
                            }
                            if let Some(label) = label
                                && !resolved.contains(label)
                            {
                                resolved.push(label.clone());
                            }
                        }
                    }
                }
            }
            if let Some(spawn_id) = first_spawn_id {
                activity.waits_for = Some(spawn_id);
                activity.origin_kind = Some(ActivityKind::SubagentSpawn);
            }
            if activity.target.is_none() && !resolved.is_empty() {
                activity.target_total = resolved.len().min(u32::MAX as usize) as u32;
                activity.extra_target = resolved.get(1).cloned();
                activity.target = Some(resolved.remove(0));
            }
        }

        prior_tools.push((item.id.as_str(), tool, activity.clone()));
        activities.insert(item.id.clone(), activity);
    }

    activities
}

/// Extract the active turn-level intent (Spec §1.3 precedence #3) from the latest
/// in-progress `TodoWrite`/`update_plan` call in the current turn, only if that text
/// is not already visible as an assistant bubble.
pub fn derive_turn_intent(items: &[Item]) -> Option<String> {
    let start = items
        .iter()
        .rposition(|item| item.role == Role::User && item.question_replies().next().is_none())
        .map(|i| i + 1)
        .unwrap_or(0);
    let turn_items = &items[start..];
    let candidate = turn_items.iter().rev().find_map(|item| {
        let tool = item.tool()?;
        let short = tool
            .name
            .strip_prefix("Run ")
            .unwrap_or(&tool.name)
            .rsplit("__")
            .next()
            .unwrap_or(&tool.name)
            .to_ascii_lowercase();
        if !matches!(short.as_str(), "todowrite" | "update_plan") {
            return None;
        }
        let args = serde_json::from_str::<Value>(&tool.arguments).ok()?;
        extract_active_todo_form(&args)
    })?;
    // Never duplicate text already visible as a bubble in this turn.
    let already_visible = turn_items.iter().any(|item| {
        item.role == Role::Assistant
            && item.blocks.iter().any(|b| match b {
                Block::Text(t) => t.contains(&candidate),
                _ => false,
            })
    });
    (!already_visible).then_some(candidate)
}

fn format_template(kind: ActivityKind, target: Option<&str>) -> String {
    match (kind, target) {
        (ActivityKind::Read, Some(t)) => format!("读取 {t}"),
        (ActivityKind::Read, None) => "读取文件".into(),
        (ActivityKind::Edit, Some(t)) => format!("修改 {t}"),
        (ActivityKind::Edit, None) => "修改文件".into(),
        (ActivityKind::Create, Some(t)) => format!("创建 {t}"),
        (ActivityKind::Create, None) => "创建文件".into(),
        (ActivityKind::DeleteClean, Some(t)) => format!("清理 {t}"),
        (ActivityKind::DeleteClean, None) => "清理文件".into(),
        (ActivityKind::Search, Some(t)) => format!("搜索 “{t}”"),
        (ActivityKind::Search, None) => "搜索代码".into(),
        (ActivityKind::List, Some(t)) => format!("查看 {t} 目录"),
        (ActivityKind::List, None) => "查看目录".into(),
        (ActivityKind::Test, Some(t)) => format!("运行测试 {t}"),
        (ActivityKind::Test, None) => "运行测试".into(),
        (ActivityKind::Build, Some(t)) => format!("构建 {t}"),
        (ActivityKind::Build, None) => "构建项目".into(),
        (ActivityKind::Run, Some(t)) => format!("运行 {t}"),
        (ActivityKind::Run, None) => "运行命令".into(),
        (ActivityKind::SendInput, Some(t)) => format!("向「{t}」输入"),
        (ActivityKind::SendInput, None) => "向命令输入".into(),
        (ActivityKind::Logs, Some(t)) => format!("查看 {t} 日志"),
        (ActivityKind::Logs, None) => "查看日志".into(),
        (ActivityKind::GitInspect, Some(t)) => format!("查看 Git {t}"),
        (ActivityKind::GitInspect, None) => "查看改动".into(),
        (ActivityKind::GitWrite, Some(t)) => format!("执行 Git {t}"),
        (ActivityKind::GitWrite, None) => "更新仓库".into(),
        (ActivityKind::Install, Some(t)) => format!("安装 {t}"),
        (ActivityKind::Install, None) => "安装依赖".into(),
        (ActivityKind::Process, Some(t)) => format!("检查进程 {t}"),
        (ActivityKind::Process, None) => "检查进程".into(),
        (ActivityKind::Request, Some(t)) => format!("请求 {t}"),
        (ActivityKind::Request, None) => "发起网络请求".into(),
        (ActivityKind::WebSearch, Some(t)) => format!("搜索网页 “{t}”"),
        (ActivityKind::WebSearch, None) => "搜索网页".into(),
        (ActivityKind::WebRead, Some(t)) => format!("读取网页 {t}"),
        (ActivityKind::WebRead, None) => "读取网页".into(),
        (ActivityKind::Browser, Some(t)) => format!("浏览 {t}"),
        (ActivityKind::Browser, None) => "操作浏览器".into(),
        (ActivityKind::Desktop, Some(t)) => format!("操作桌面 {t}"),
        (ActivityKind::Desktop, None) => "操作桌面".into(),
        (ActivityKind::Screenshot, _) => "截取屏幕".into(),
        (ActivityKind::Image, Some(t)) => format!("查看图片 {t}"),
        (ActivityKind::Image, None) => "查看图片".into(),
        (ActivityKind::Plan, Some(t)) => format!("更新计划：{t}"),
        (ActivityKind::Plan, None) => "更新计划".into(),
        (ActivityKind::SubagentSpawn, Some(t)) => format!("委派子任务「{t}」"),
        (ActivityKind::SubagentSpawn, None) => "委派子任务".into(),
        (ActivityKind::SubagentWait, Some(t)) => format!("等待子任务「{t}」"),
        (ActivityKind::SubagentWait, None) => "等待子任务".into(),
        (ActivityKind::WaitCommand, Some(t)) => format!("等待「{t}」完成"),
        (ActivityKind::WaitCommand, None) => "等待命令输出".into(),
        (ActivityKind::Mcp, Some(t)) => t.to_owned(),
        (ActivityKind::Mcp, None) => "调用扩展工具".into(),
        (ActivityKind::Script, _) => "运行代码片段".into(),
        (ActivityKind::Other, Some(t)) => t.to_owned(),
        (ActivityKind::Other, None) => "执行操作".into(),
        (ActivityKind::SwitchMode, Some(t)) => format!("切换到 {t}"),
        (ActivityKind::SwitchMode, None) => "切换模式".into(),
    }
}

fn format_counted(kind: ActivityKind, count: u32) -> String {
    match kind {
        ActivityKind::Read => format!("读取 {count} 个文件"),
        ActivityKind::Edit => format!("修改 {count} 个文件"),
        ActivityKind::Create => format!("创建 {count} 个文件"),
        ActivityKind::DeleteClean => format!("清理 {count} 项"),
        ActivityKind::Search => format!("搜索 {count} 次"),
        ActivityKind::List => format!("查看 {count} 个目录"),
        ActivityKind::Test => format!("运行测试 {count} 次"),
        ActivityKind::Build => format!("构建 {count} 次"),
        ActivityKind::Run => format!("运行 {count} 个命令"),
        ActivityKind::SendInput => format!("输入命令 {count} 次"),
        ActivityKind::Logs => format!("查看 {count} 份日志"),
        ActivityKind::GitInspect => format!("查看 Git {count} 次"),
        ActivityKind::GitWrite => format!("执行 Git 操作 {count} 次"),
        ActivityKind::Install => format!("安装 {count} 次"),
        ActivityKind::Process => format!("检查进程 {count} 次"),
        ActivityKind::Request => format!("发起 {count} 个请求"),
        ActivityKind::WebSearch => format!("搜索网页 {count} 次"),
        ActivityKind::WebRead => format!("读取 {count} 个网页"),
        ActivityKind::Browser => format!("浏览 {count} 次"),
        ActivityKind::Desktop => format!("操作桌面 {count} 次"),
        ActivityKind::Screenshot => format!("截取屏幕 {count} 次"),
        ActivityKind::Image => format!("查看 {count} 张图片"),
        ActivityKind::Plan => format!("更新计划 {count} 次"),
        ActivityKind::SubagentSpawn => format!("委派 {count} 个子任务"),
        ActivityKind::SubagentWait => format!("等待子任务 {count} 次"),
        ActivityKind::WaitCommand => format!("等待命令输出 {count} 次"),
        ActivityKind::Mcp => format!("调用扩展工具 {count} 次"),
        ActivityKind::Script => format!("运行 {count} 段代码"),
        ActivityKind::Other => format!("执行 {count} 项操作"),
        ActivityKind::SwitchMode => format!("切换模式 {count} 次"),
    }
}

fn format_target_display(activity: &ToolActivity) -> Option<String> {
    if matches!(
        activity.kind,
        ActivityKind::WaitCommand | ActivityKind::SendInput
    ) && let Some(origin_kind) = activity.origin_kind
    {
        return Some(format_template(origin_kind, activity.target.as_deref()));
    }
    match activity.target.as_deref() {
        Some(t) if activity.target_total >= 2 => {
            if matches!(
                activity.kind,
                ActivityKind::Read | ActivityKind::Edit | ActivityKind::Create
            ) {
                Some(format!("{t} 等 {} 个文件", activity.target_total))
            } else if activity.target_total == 2
                && let Some(extra) = activity.extra_target.as_deref()
            {
                Some(format!("{t}、{extra}"))
            } else if activity.target_total > 2
                && let Some(extra) = activity.extra_target.as_deref()
            {
                Some(format!("{t}、{extra} 等 {} 项", activity.target_total))
            } else {
                Some(format!("{t} 等 {} 项", activity.target_total))
            }
        }
        Some(t) => Some(t.to_owned()),
        None => None,
    }
}

fn format_detail_display(detail: &ToolDetail) -> Option<String> {
    match detail {
        ToolDetail::DiffStat {
            added: 0,
            removed: 0,
        } => None,
        ToolDetail::DiffStat { added, removed: 0 } => Some(format!("+{added}")),
        ToolDetail::DiffStat { added: 0, removed } => Some(format!("−{removed}")),
        ToolDetail::DiffStat { added, removed } => Some(format!("+{added} −{removed}")),
        ToolDetail::Directory { path } => Some(format!("位于 {path}")),
        ToolDetail::Filter { pattern } => Some(format!("筛选 {pattern}")),
    }
}

/// Test oracle and CLI formatter matching `docs/spec/client-interaction.md §5.2` (#107).
/// Never call this to populate FFI fields (clients render `ToolActivity` locally, B-13).
pub fn format_activity_line(activity: &ToolActivity) -> String {
    if activity.hidden {
        return String::new();
    }
    let base = if let Some(intent) = &activity.intent {
        intent.clone()
    } else {
        let display_target = format_target_display(activity);
        if display_target.is_none() && activity.target_total >= 2 {
            format_counted(activity.kind, activity.target_total)
        } else {
            format_template(activity.kind, display_target.as_deref())
        }
    };
    let mut parts = vec![base];
    if let Some(detail) = activity.detail.as_ref().and_then(format_detail_display) {
        parts.push(detail);
    }
    if activity.step_total >= 2 {
        parts.push(format!("共 {} 步", activity.step_total));
    }
    parts.join(" · ")
}

impl Tool {
    /// Single-tool derivation helper (defaults phase from `complete`/`failed`).
    pub fn activity(&self) -> ToolActivity {
        let phase = if self.failed {
            ToolPhase::Failed
        } else if self.complete {
            ToolPhase::Completed
        } else {
            ToolPhase::Interrupted
        };
        derive_tool_activity(self, phase)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn call(name: &str, arguments: impl ToString) -> Tool {
        Tool {
            name: name.into(),
            arguments: arguments.to_string(),
            output: "private result".into(),
            complete: true,
            ..Default::default()
        }
    }

    fn tool_item(id: &str, tool: Tool) -> Item {
        Item::new(id.into(), Role::Tool, vec![Block::Tool(tool)])
    }

    #[test]
    fn spec_table_codex_exec_without_comment_derives_search_and_dir() {
        let script =
            r#"const out = await tools.exec_command({cmd: "rg unread macos"}); console.log(out);"#;
        let act = derive_tool_activity(&call("exec", script), ToolPhase::Completed);
        assert_eq!(act.kind, ActivityKind::Search);
        assert_eq!(act.intent, None);
        assert_eq!(act.target.as_deref(), Some("unread"));
        assert_eq!(
            act.detail,
            Some(ToolDetail::Directory {
                path: "macos/".into()
            })
        );
        assert_eq!(format_activity_line(&act), "搜索 “unread” · 位于 macos/");
    }

    #[test]
    fn spec_table_write_stdin_correlates_to_originating_cargo_test() {
        let mut exec = call("exec_command", json!({"cmd": "cargo test -p kite-app"}));
        exec.output = "Process running with session ID 7\nrunning 12 tests".into();
        let poll = call(
            "write_stdin",
            json!({"session_id": 7, "chars": "", "yield_time_ms": 10000}),
        );
        let items = vec![tool_item("call-1", exec), tool_item("call-2", poll)];
        let projected = project_tool_activities(&items, false);
        let poll_act = &projected["call-2"];
        assert_eq!(poll_act.kind, ActivityKind::WaitCommand);
        assert_eq!(poll_act.waits_for.as_deref(), Some("call-1"));
        assert_eq!(poll_act.origin_kind, Some(ActivityKind::Test));
        assert_eq!(poll_act.target.as_deref(), Some("kite-app"));
        assert_eq!(
            format_activity_line(poll_act),
            "等待「运行测试 kite-app」完成"
        );
    }

    #[test]
    fn spec_table_rm_rf_and_log_pipe_grep() {
        let rm = derive_tool_activity(
            &call("Bash", json!({"command": "rm -rf build .cache"})),
            ToolPhase::Completed,
        );
        assert_eq!(rm.kind, ActivityKind::DeleteClean);
        assert_eq!(rm.target.as_deref(), Some("build"));
        assert_eq!(rm.extra_target.as_deref(), Some(".cache"));
        assert_eq!(rm.target_total, 2);
        assert_eq!(format_activity_line(&rm), "清理 build、.cache");

        let log = derive_tool_activity(
            &call(
                "exec_command",
                json!({"cmd": "tail -n 200 ~/Library/Logs/kite-node.log | grep ERR"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(log.kind, ActivityKind::Logs);
        assert_eq!(log.target.as_deref(), Some("kite-node.log"));
        assert_eq!(
            log.detail,
            Some(ToolDetail::Filter {
                pattern: "ERR".into()
            })
        );
        assert_eq!(
            format_activity_line(&log),
            "查看 kite-node.log 日志 · 筛选 ERR"
        );
    }

    #[test]
    fn spec_table_claude_read_edit_grep_and_agy_summary() {
        let read = derive_tool_activity(
            &call(
                "Read",
                json!({"file_path": "/repo/crates/kite-app/src/core.rs"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(read.kind, ActivityKind::Read);
        assert_eq!(read.target.as_deref(), Some("core.rs"));

        let edit = derive_tool_activity(
            &call(
                "Edit",
                json!({"file_path": "src/foo.rs", "old_string": "a\nb", "new_string": "a\nc\nd\ne"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(edit.kind, ActivityKind::Edit);
        assert_eq!(edit.target.as_deref(), Some("src/foo.rs"));
        assert_eq!(
            edit.detail,
            Some(ToolDetail::DiffStat {
                added: 3,
                removed: 1
            })
        );

        let grep = derive_tool_activity(
            &call("Grep", json!({"pattern": "unread_count", "path": "macos"})),
            ToolPhase::Completed,
        );
        assert_eq!(grep.kind, ActivityKind::Search);
        assert_eq!(grep.target.as_deref(), Some("unread_count"));
        assert_eq!(
            grep.detail,
            Some(ToolDetail::Directory {
                path: "macos/".into()
            })
        );

        let agy = derive_tool_activity(
            &call(
                "Run run_command",
                json!({"CommandLine": "git status", "toolSummary": "检查未提交改动"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(agy.kind, ActivityKind::GitInspect);
        assert_eq!(agy.intent.as_deref(), Some("检查未提交改动"));
    }

    #[test]
    fn spec_table_acp_metadata_mcp_unknown_and_hidden_title() {
        let acp = Tool {
            name: "edit_file".into(),
            title: Some("Edit README.md".into()),
            kind: Some("edit".into()),
            locations: vec!["README.md".into()],
            arguments: "{}".into(),
            complete: true,
            ..Default::default()
        };
        let acp_act = derive_tool_activity(&acp, ToolPhase::Completed);
        assert_eq!(acp_act.kind, ActivityKind::Edit);
        assert_eq!(acp_act.intent, None);
        assert_eq!(acp_act.target.as_deref(), Some("README.md"));
        assert_eq!(format_activity_line(&acp_act), "修改 README.md");

        let acp_think = Tool {
            name: "think".into(),
            kind: Some("think".into()),
            arguments: "{}".into(),
            complete: true,
            ..Default::default()
        };
        assert!(derive_tool_activity(&acp_think, ToolPhase::Completed).hidden);

        let mcp = derive_tool_activity(
            &call("mcp__linear__list_issues", json!({})),
            ToolPhase::Completed,
        );
        assert_eq!(mcp.kind, ActivityKind::Mcp);
        assert_eq!(mcp.target.as_deref(), Some("linear · list issues"));

        for title_call in [
            call("kite_session_title", json!({"title": "Fix bug"})),
            call(
                "mcp__kite_acp__kite_session_title",
                json!({"title": "Fix bug"}),
            ),
            call(
                "Run mcp_kite_acp_kite_session_title",
                json!({"title": "Fix bug"}),
            ),
            call(
                "exec",
                r#"await tools.mcp__kite_acp__kite_session_title({title: "Fix bug"})"#,
            ),
        ] {
            assert!(
                derive_tool_activity(&title_call, ToolPhase::Completed).hidden,
                "expected hidden for {}",
                title_call.name
            );
        }
    }

    #[test]
    fn spec_table_deferred_args_match_full_args() {
        let full_patch = "*** Begin Patch\n*** Update File: crates/kite-agent/src/tool_activity.rs\n@@\n-old\n+new1\n+new2\n*** End Patch";
        let full = derive_tool_activity(&call("apply_patch", full_patch), ToolPhase::Completed);
        let deferred = derive_tool_activity(
            &call(
                "apply_patch",
                json!({
                    "_kite_patch": {
                        "files": [{"path": "crates/kite-agent/src/tool_activity.rs", "kind": "update", "added": 2, "removed": 1}],
                        "total": 1
                    }
                }),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(full.kind, deferred.kind);
        assert_eq!(full.target, deferred.target);
        assert_eq!(full.detail, deferred.detail);
        assert_eq!(
            deferred.detail,
            Some(ToolDetail::DiffStat {
                added: 2,
                removed: 1
            })
        );

        let full_exec = "// 核对跨平台文案\n".to_owned()
            + &"const pad = 'x';\n".repeat(60)
            + "await tools.exec_command({cmd: 'rg unread macos'});";
        let full_exec_act = derive_tool_activity(&call("exec", &full_exec), ToolPhase::Completed);
        let deferred_exec_act = derive_tool_activity(
            &call(
                "exec",
                json!({
                    "comment": "核对跨平台文案",
                    "_kite_exec_calls": [{"tool": "exec_command", "firstStringArg": "rg unread macos"}]
                }),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(full_exec_act.kind, deferred_exec_act.kind);
        assert_eq!(full_exec_act.intent, deferred_exec_act.intent);
        assert_eq!(full_exec_act.target, deferred_exec_act.target);
        assert_eq!(full_exec_act.detail, deferred_exec_act.detail);
        assert_eq!(full_exec_act.intent.as_deref(), Some("核对跨平台文案"));
        assert_eq!(full_exec_act.target.as_deref(), Some("unread"));
    }

    #[test]
    fn spec_table_secrets_redaction_strips_all_credentials() {
        let cmd = r#"API_KEY=sk-1234567890abcdef1234567890 curl -H "Authorization: Bearer super_secret_token" --token ghp_abcdefghijklmnopqrstuvwxyz1234567890 "https://alice:hunter2@api.example.com/v1/deploy?api_key=AKIAIOSFODNN7EXAMPLE&sig=0123456789abcdef0123456789abcdef01234567""#;
        let act = derive_tool_activity(
            &call(
                "Bash",
                json!({
                    "command": cmd,
                    "description": "Deploy with Bearer mysecret and sk-9876543210abcdef"
                }),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(act.kind, ActivityKind::Request);
        assert_eq!(act.target.as_deref(), Some("api.example.com/v1/deploy"));
        let all_fields = format!("{:?} {:?} {:?}", act.intent, act.target, act.detail);
        for secret in [
            "sk-1234567890",
            "sk-9876543210",
            "super_secret_token",
            "mysecret",
            "ghp_abcdef",
            "alice",
            "hunter2",
            "AKIAIOSFODNN7EXAMPLE",
            "0123456789abcdef0123456789abcdef",
            "api_key=",
            "Bearer",
        ] {
            assert!(
                !all_fields.contains(secret),
                "leaked secret `{secret}` in {all_fields}"
            );
        }

        // Short Bearer/Basic/Token credentials after `Authorization:` must never leak (even ≤ 32 chars without prefix).
        for (input, secret) in [
            (
                "Deploy Authorization: Bearer myshorttoken123 now",
                "myshorttoken123",
            ),
            ("Call Authorization: Basic dXNlcjpwYXNz ok", "dXNlcjpwYXNz"),
            ("Fetch Authorization: Token shorttok done", "shorttok"),
            ("Send Authorization: rawshortsecret ok", "rawshortsecret"),
            (
                "Send Authorization:Bearer gluedshort123 ok",
                "gluedshort123",
            ),
            (
                r#"curl -H "Authorization: Bearer myshorttoken123" api"#,
                "myshorttoken123",
            ),
        ] {
            let redacted = redact_secrets(input);
            assert!(
                !redacted.contains(secret),
                "redact_secrets leaked `{secret}` in `{redacted}` (input: `{input}`)"
            );
            assert!(
                !redacted.to_ascii_lowercase().contains("authorization"),
                "redact_secrets kept Authorization header in `{redacted}`"
            );
        }
        // B-4: quoted multi-word secrets, delimiter-wrapped prefixes, and 36-char alpha-only base64.
        for (input, secret) in [
            ("verify --password \"sample phrase\"", "phrase"),
            ("audit TOKEN='synthetic example'", "example"),
            ("check (sk-example)", "sk-example"),
            (
                "token ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij done",
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghij",
            ),
        ] {
            let redacted = redact_secrets(input);
            assert!(
                !redacted.contains(secret),
                "B-4 leaked `{secret}` in `{redacted}` (input: `{input}`)"
            );
        }
        // B-4 Round 2: apostrophes in prose, quoted composite commands, CJK colon delimiters,
        // and slash-containing base64 tokens must never leak secrets.
        for (input, forbidden) in [
            ("don't print TOKEN=synthetic", "synthetic"),
            ("verify \"run --password sample phrase\"", "phrase"),
            ("verify \"run --password sample phrase\"", "password"),
            ("检查：sk-example", "sk-example"),
            (
                "check ABCDEFGHIJKLMNO/PQRSTUVWXYZ123456789",
                "ABCDEFGHIJKLMNO/PQRSTUVWXYZ123456789",
            ),
        ] {
            let result = finalize_intent(input, "Bash", None).unwrap_or_default();
            assert!(
                !result.contains(forbidden),
                "B-4 Round 2 leaked `{forbidden}` in `{result}` (input: `{input}`)"
            );
        }
        // B-4 Round 3: delimited flag+value, quoted URL+flag, and secret prefix in path segments
        // must never leak via intent, target, or detail.
        for (input, forbidden) in [
            ("检查：--password synthetic", "synthetic"),
            (
                "verify \"https://example.org --token synthetic\"",
                "synthetic",
            ),
            (
                "verify \"https://example.org --token synthetic\"",
                "--token",
            ),
            ("check '/tmp/sk-example'", "sk-example"),
        ] {
            for out in [
                finalize_intent(input, "Bash", None).unwrap_or_default(),
                finalize_target(input, false).unwrap_or_default(),
                finalize_detail(input).unwrap_or_default(),
            ] {
                assert!(
                    !out.contains(forbidden),
                    "B-4 Round 3 leaked `{forbidden}` in `{out}` (input: `{input}`)"
                );
            }
        }
        // B-4 Round 5: structural fail-closed redaction omits the entire field on any secret signal
        // across adjacent quotes, full-width spaces (U+3000), and flags ending a quoted segment.
        for input in [
            "check 'ok'\"run --password synthetic\"",
            "检查：\"run\u{3000}--password\u{3000}synthetic\"",
            "检查：'run --password' synthetic",
            "检查：\"run --password synthetic\"",
            "check 'C:\\tmp\\sk-example'",
            "verify \"https://example.org --token synthetic\"",
        ] {
            assert_eq!(
                finalize_intent(input, "Bash", None),
                None,
                "B-4 Round 5 intent must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_target(input, false),
                None,
                "B-4 Round 5 target must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_detail(input),
                None,
                "B-4 Round 5 detail must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_turn_intent(input),
                None,
                "B-4 Round 5 turn_intent must fail closed for `{input}`"
            );
        }
        // B-4 Round 6: embedded URLs with userinfo, URL queries, and schemeless path queries
        // must fail closed across all four entrypoints, while standalone pure URLs still sanitize
        // and benign prose questions remain intact.
        for input in [
            "check https://demo:synthetic@host/p?q",
            "open https://host/path?synthetic",
            "host.test/p?synthetic",
            "check demo:synthetic@host",
            "检查：\"https://host/path?synthetic\"",
        ] {
            assert_eq!(
                finalize_intent(input, "Bash", None),
                None,
                "B-4 Round 6 intent must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_target(input, false),
                None,
                "B-4 Round 6 target must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_detail(input),
                None,
                "B-4 Round 6 detail must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_turn_intent(input),
                None,
                "B-4 Round 6 turn_intent must fail closed for `{input}`"
            );
        }
        assert_eq!(
            finalize_target("https://api.example.com/v1?token=secret", false).as_deref(),
            Some("api.example.com/v1")
        );
        assert_eq!(
            finalize_target("https://demo:synthetic@host/p?q", false).as_deref(),
            Some("host/p")
        );
        assert_eq!(
            finalize_intent("Why did it fail?", "Bash", None).as_deref(),
            Some("Why did it fail?")
        );
        // B-4 Round 8: an earlier `?` in the same token must never mask a later URL query
        // across ASCII/CJK punctuation and brackets, while benign prose questions stay intact.
        for input in [
            "Why?(host.test/p?synthetic)",
            "Why?（host.test/p?synthetic）",
            "打开?见：host.test/p?synthetic",
            "完成？(host.test/p?synthetic)",
        ] {
            assert_eq!(
                finalize_intent(input, "Bash", None),
                None,
                "B-4 Round 8 intent must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_target(input, false),
                None,
                "B-4 Round 8 target must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_detail(input),
                None,
                "B-4 Round 8 detail must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_turn_intent(input),
                None,
                "B-4 Round 8 turn_intent must fail closed for `{input}`"
            );
        }
        assert_eq!(
            finalize_intent("What? Really?", "Bash", None).as_deref(),
            Some("What? Really?")
        );
        assert_eq!(
            finalize_turn_intent("完成吗？").as_deref(),
            Some("完成吗？")
        );
        // B-4 Round 7: raw whitespace-split token check catches scheme-relative `//` authorities,
        // commas inside userinfo, and parentheses in paths before any punctuation splitting runs.
        for input in [
            "open //demo@host/path",
            "open //demo:ab,cd@host/path",
            "open host.test/p(a)?synthetic",
            "open (//demo@host/path)",
            "open demo@host/path",
            "open host/path?",
        ] {
            assert_eq!(
                finalize_intent(input, "Bash", None),
                None,
                "B-4 Round 7 intent must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_target(input, false),
                None,
                "B-4 Round 7 target must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_detail(input),
                None,
                "B-4 Round 7 detail must fail closed for `{input}`"
            );
            assert_eq!(
                finalize_turn_intent(input),
                None,
                "B-4 Round 7 turn_intent must fail closed for `{input}`"
            );
        }
        // B-3: non-ASCII identifiers, comments, and strings after `tools.` must never panic.
        for script in [
            "await tools.读取文件()",
            "// 中文注释\nawait tools.exec_command({ cmd: \"echo 你好\" });",
            "const s = \"🚀\"; await tools.搜索({ pattern: \"你好\" });",
        ] {
            let _ = scan_exec_script_calls(script);
            let _ = derive_tool_activity(&call("exec", script), ToolPhase::Completed);
        }
    }

    #[test]
    fn business_fields_are_not_activity_metadata() {
        let payload = json!({
            "subject": "跟进",
            "description": "客户要求周五前提供内部报价",
            "Description": "内部报价",
            "title": "内部事项"
        });
        for name in [
            "TaskCreate",
            "TaskUpdate",
            "CreateIssue",
            "js",
            "other_cua_repl",
            "mcp__other__Bash",
        ] {
            let act = derive_tool_activity(&call(name, &payload), ToolPhase::Completed);
            assert!(
                act.intent.is_none(),
                "{name} leaked intent: {:?}",
                act.intent
            );
        }
    }

    #[test]
    fn phase_marks_incomplete_calls_interrupted_once_turn_ends() {
        let mut incomplete = call("Read", json!({"file_path": "Cargo.toml"}));
        incomplete.complete = false;
        let items = vec![
            Item::new("u1".into(), Role::User, vec![Block::Text("hi".into())]),
            tool_item("t1", incomplete.clone()),
            Item::new("u2".into(), Role::User, vec![Block::Text("next".into())]),
            tool_item("t2", incomplete),
        ];
        // Turn 2 is active: t1 (from finished turn 1) is Interrupted, t2 is Running.
        let active = project_tool_activities(&items, true);
        assert_eq!(active["t1"].phase, ToolPhase::Interrupted);
        assert_eq!(active["t2"].phase, ToolPhase::Running);

        // When session is idle, both are Interrupted.
        let idle = project_tool_activities(&items, false);
        assert_eq!(idle["t1"].phase, ToolPhase::Interrupted);
        assert_eq!(idle["t2"].phase, ToolPhase::Interrupted);
    }

    #[test]
    fn shell_unwrapping_and_priority_select_most_significant_segment() {
        let act = derive_tool_activity(
            &call(
                "Bash",
                json!({"command": "cd /repo && FOO=secret_val timeout 30 sudo bash -lc 'ls -la && cargo test -p kite-app'"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(act.kind, ActivityKind::Test);
        assert_eq!(act.target.as_deref(), Some("kite-app"));
    }

    #[test]
    fn cua_repl_js_never_becomes_script() {
        let browser = derive_tool_activity(
            &call(
                "mcp__cua_repl__js",
                json!({"title": "查看移动端布局", "code": "await tab.getState()"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(browser.kind, ActivityKind::Browser);
        assert_eq!(browser.intent.as_deref(), Some("查看移动端布局"));

        let no_title = derive_tool_activity(
            &call(
                "mcp__cua_repl__js",
                json!({"code": "await desktop.screenshot()"}),
            ),
            ToolPhase::Completed,
        );
        assert_eq!(no_title.kind, ActivityKind::Screenshot);
    }

    #[test]
    fn write_stdin_input_command_status_subagent_wait_plan_and_multi_exec() {
        // B-14: write_stdin with non-empty chars is SendInput and MUST NOT fold (waits_for == None).
        let mut exec = call("exec_command", json!({"cmd": "cargo test -p kite-app"}));
        exec.output = "Process running with session ID 9\n".into();
        let input_call = call("write_stdin", json!({"session_id": 9, "chars": "y\n"}));
        let proj =
            project_tool_activities(&[tool_item("c1", exec), tool_item("c2", input_call)], false);
        assert_eq!(proj["c2"].kind, ActivityKind::SendInput);
        assert_eq!(proj["c2"].waits_for, None);
        assert_eq!(proj["c2"].origin_kind, Some(ActivityKind::Test));
        assert_eq!(proj["c2"].target.as_deref(), Some("kite-app"));
        assert_eq!(
            format_activity_line(&proj["c2"]),
            "向「运行测试 kite-app」输入"
        );

        // command_status correlates via CommandId to run_command
        let mut run = call("Run run_command", json!({"CommandLine": "npm run build"}));
        run.output = r#"{"CommandId":"cmd-42","status":"running"}"#.into();
        let poll = call("command_status", json!({"CommandId": "cmd-42"}));
        let proj = project_tool_activities(&[tool_item("r1", run), tool_item("r2", poll)], false);
        assert_eq!(proj["r2"].kind, ActivityKind::WaitCommand);
        assert_eq!(proj["r2"].waits_for.as_deref(), Some("r1"));
        assert_eq!(proj["r2"].origin_kind, Some(ActivityKind::Build));
        assert_eq!(proj["r2"].target.as_deref(), Some("build"));
        assert_eq!(format_activity_line(&proj["r2"]), "等待「构建 build」完成");

        // B-14: kite_session_wait_any resolves child labels AND waits_for spawn entry ID.
        let mut spawn = call(
            "mcp__kite_acp__kite_session_spawn",
            json!({"label": "rust-core-dev", "prompt": "fix bugs"}),
        );
        spawn.output = r#"{"session_id":"child-1"}"#.into();
        let wait_any = call(
            "mcp__kite_acp__kite_session_wait_any",
            json!({"session_ids": ["child-1"]}),
        );
        let proj =
            project_tool_activities(&[tool_item("s1", spawn), tool_item("s2", wait_any)], false);
        assert_eq!(proj["s2"].kind, ActivityKind::SubagentWait);
        assert_eq!(proj["s2"].waits_for.as_deref(), Some("s1"));
        assert_eq!(proj["s2"].origin_kind, Some(ActivityKind::SubagentSpawn));
        assert_eq!(proj["s2"].target.as_deref(), Some("rust-core-dev"));

        // TodoWrite derives Plan target AND turn intent (unless already in assistant bubble)
        let todo = call(
            "TodoWrite",
            json!({"todos": [{"content": "修复计数", "activeForm": "正在修复未读计数", "status": "in_progress"}]}),
        );
        let todo_act = derive_tool_activity(&todo, ToolPhase::Completed);
        assert_eq!(todo_act.kind, ActivityKind::Plan);
        assert_eq!(todo_act.target.as_deref(), Some("正在修复未读计数"));
        assert_eq!(
            format_activity_line(&todo_act),
            "更新计划：正在修复未读计数"
        );
        let items_no_dup = vec![
            Item::new("u1".into(), Role::User, vec![Block::Text("fix".into())]),
            tool_item("td1", todo.clone()),
        ];
        assert_eq!(
            derive_turn_intent(&items_no_dup).as_deref(),
            Some("正在修复未读计数")
        );
        let items_with_dup = vec![
            Item::new("u1".into(), Role::User, vec![Block::Text("fix".into())]),
            Item::new(
                "a1".into(),
                Role::Assistant,
                vec![Block::Text("正在修复未读计数，马上就好".into())],
            ),
            tool_item("td1", todo),
        ];
        assert_eq!(derive_turn_intent(&items_with_dup), None);

        // Multi-step Promise.all exec picks most significant kind + structured `step_total`
        let multi = r#"
const [a, b] = await Promise.all([
  tools.exec_command({ cmd: `cat src/a.rs` }),
  tools.exec_command({ cmd: `cargo test -p kite-agent` }),
]);
"#;
        let multi_act = derive_tool_activity(&call("exec", multi), ToolPhase::Completed);
        assert_eq!(multi_act.kind, ActivityKind::Test);
        assert_eq!(multi_act.target.as_deref(), Some("kite-agent"));
        assert_eq!(multi_act.step_total, 2);
        assert_eq!(
            format_activity_line(&multi_act),
            "运行测试 kite-agent · 共 2 步"
        );

        // B-14 Round 2: unlabeled kite_session_spawn (cwd only) still registers waits_for for wait_any!
        let mut unlabeled_spawn =
            call("mcp__kite_acp__kite_session_spawn", json!({"cwd": "/repo"}));
        unlabeled_spawn.output = r#"{"peer":"self","sessionId":"child-nolabel"}"#.into();
        let wait_unlabeled = call(
            "mcp__kite_acp__kite_session_wait_any",
            json!({"targets": [{"peer": "self", "sessionId": "child-nolabel"}]}),
        );
        let proj = project_tool_activities(
            &[
                tool_item("su1", unlabeled_spawn),
                tool_item("su2", wait_unlabeled),
            ],
            false,
        );
        assert_eq!(proj["su2"].kind, ActivityKind::SubagentWait);
        assert_eq!(proj["su2"].waits_for.as_deref(), Some("su1"));
        assert_eq!(proj["su2"].origin_kind, Some(ActivityKind::SubagentSpawn));
        assert_eq!(proj["su2"].target, None);

        // B-18: Pin canonical 30-variant ActivityKind significance ordering (#125).
        let canonical = [
            ActivityKind::DeleteClean,
            ActivityKind::GitWrite,
            ActivityKind::Test,
            ActivityKind::Build,
            ActivityKind::Install,
            ActivityKind::Create,
            ActivityKind::Edit,
            ActivityKind::SubagentSpawn,
            ActivityKind::Logs,
            ActivityKind::Request,
            ActivityKind::Browser,
            ActivityKind::Desktop,
            ActivityKind::Screenshot,
            ActivityKind::Process,
            ActivityKind::WebSearch,
            ActivityKind::WebRead,
            ActivityKind::Search,
            ActivityKind::Read,
            ActivityKind::Image,
            ActivityKind::List,
            ActivityKind::GitInspect,
            ActivityKind::Plan,
            ActivityKind::Mcp,
            ActivityKind::Run,
            ActivityKind::SendInput,
            ActivityKind::Script,
            ActivityKind::Other,
            ActivityKind::SubagentWait,
            ActivityKind::WaitCommand,
            ActivityKind::SwitchMode,
        ];
        assert_eq!(canonical.len(), 30);
        for pair in canonical.windows(2) {
            assert!(
                pair[0].significance() > pair[1].significance(),
                "expected {:?} ({}) > {:?} ({})",
                pair[0],
                pair[0].significance(),
                pair[1],
                pair[1].significance(),
            );
        }

        // ACP switch_mode -> ActivityKind::SwitchMode with raw mode target
        let sw = Tool {
            name: "switch_mode".into(),
            kind: Some("switch_mode".into()),
            arguments: json!({"mode": "plan"}).to_string(),
            complete: true,
            ..Default::default()
        };
        let sw_act = derive_tool_activity(&sw, ToolPhase::Completed);
        assert_eq!(sw_act.kind, ActivityKind::SwitchMode);
        assert_eq!(sw_act.target.as_deref(), Some("plan"));
        assert_eq!(format_activity_line(&sw_act), "切换到 plan");
    }
}
