//! Durable host-owned conversation metadata. Provider history remains authoritative.
use crate::{
    composer::{self, Error},
    history,
};
use kite_ssh::Session;
use kite_terminal::api::{Agent, AgentSession};
use serde::{Deserialize, Serialize};
use std::{io::Read, time::Duration};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionParent {
    pub machine: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DelegationPolicy {
    Strict,
    HumanInTheLoop,
    IsolatedAuto,
    Auto,
}

impl DelegationPolicy {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Strict => "strict",
            Self::HumanInTheLoop => "human_in_the_loop",
            Self::IsolatedAuto => "isolated_auto",
            Self::Auto => "auto",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionDelegation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<SessionParent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawned_by: Option<SessionParent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    pub policy: DelegationPolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_isolated: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub write_lock: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inherited_from_parent: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionHandoffOrigin {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_host_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_machine: Option<String>,
    pub from_session_id: String,
    pub from_provider: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_title: Option<String>,
    pub handed_off_at_ms: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RuntimeBackend {
    HerdrCore,
    KiteHarness,
    Direct,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RuntimeAttachment {
    pub backend: RuntimeBackend,
    pub handle: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitWorkspace {
    pub repo_name: String,
    pub repo_root: String,
    pub branch: String,
    #[serde(default)]
    pub linked: bool,
    #[serde(default)]
    pub write_locked: bool,
}

fn runtime_from_agent(
    agent: &Agent,
    previous: Option<&RuntimeAttachment>,
) -> Option<RuntimeAttachment> {
    let raw_handle = if !agent.pane_id.is_empty() {
        agent.pane_id.as_str()
    } else {
        agent.terminal_id.as_str()
    };
    // The handle identifies the current owner. The history source can outlive it.
    let (backend, handle) = if raw_handle.starts_with("kite-harness-") {
        (RuntimeBackend::KiteHarness, raw_handle)
    } else if let Some(id) = raw_handle
        .strip_prefix("hc:")
        .or_else(|| agent.terminal_id.strip_prefix("hc:"))
    {
        (RuntimeBackend::HerdrCore, id)
    } else if raw_handle.starts_with("codex:") {
        (RuntimeBackend::Direct, raw_handle)
    } else {
        return None;
    };
    Some(RuntimeAttachment {
        backend,
        handle: handle.to_owned(),
        workspace_id: (!agent.workspace_id.is_empty()).then(|| agent.workspace_id.clone()),
        owner_id: previous.and_then(|rt| rt.owner_id.clone()),
    })
}

// A saved provider thread remains usable when its optional runtime is unavailable.
fn saved_runtime<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<RuntimeAttachment>, D::Error> {
    let Some(value) = Option::<serde_json::Value>::deserialize(deserializer)? else {
        return Ok(None);
    };
    if let Some(backend @ serde_json::Value::String(_)) = value.get("backend")
        && RuntimeBackend::deserialize(backend).is_err()
    {
        return Ok(None);
    }
    RuntimeAttachment::deserialize(value)
        .map(Some)
        .map_err(serde::de::Error::custom)
}

fn null_as_empty<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

/// Model resolved by the execution host. Per-turn overrides are not session defaults.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcpSelection {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub service_tier: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    pub id: String,
    pub provider: String,
    pub reference: Option<AgentSession>,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub title: String,
    #[serde(default)]
    pub automatic_title: bool,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub preview: String,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub archived: bool,
    pub created_ms: i64,
    pub updated_ms: i64,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub terminal_id: String,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub pane_id: String,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub workspace_id: String,
    #[serde(default, deserialize_with = "null_as_empty")]
    pub agent_name: String,
    #[serde(default)]
    pub subagents: Vec<crate::subagents::Subagent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delegation: Option<SessionDelegation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_selection: Option<AcpSelection>,
    #[serde(
        default,
        deserialize_with = "saved_runtime",
        skip_serializing_if = "Option::is_none"
    )]
    pub runtime: Option<RuntimeAttachment>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_workspace: Option<GitWorkspace>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff: Option<SessionHandoffOrigin>,
}
impl Record {
    pub fn is_delegated_child(&self) -> bool {
        self.delegation
            .as_ref()
            .is_some_and(|delegation| delegation.parent.is_some())
    }
    pub fn matches(&self, agent: &Agent) -> bool {
        self.reference
            .as_ref()
            .zip(agent.agent_session.as_ref())
            .is_some_and(|(a, b)| a.agent == self.provider && a == b)
            || (self.reference.is_none()
                && !self.terminal_id.is_empty()
                && self.terminal_id == agent.terminal_id)
            || (self.reference.is_none()
                && self.runtime.as_ref().is_some_and(|runtime| {
                    if runtime.handle.is_empty() {
                        return false;
                    }
                    let pane_norm = agent.pane_id.strip_prefix("hc:").unwrap_or(&agent.pane_id);
                    let term_norm = agent
                        .terminal_id
                        .strip_prefix("hc:")
                        .unwrap_or(&agent.terminal_id);
                    runtime.handle == agent.pane_id
                        || runtime.handle == agent.terminal_id
                        || (runtime.backend == RuntimeBackend::HerdrCore
                            && (runtime.handle == pane_norm || runtime.handle == term_norm))
                }))
    }
    pub fn draft(
        id: String,
        provider: String,
        title: String,
        cwd: Option<String>,
        now: i64,
    ) -> Self {
        Self {
            id,
            provider,
            reference: None,
            automatic_title: title.is_empty(),
            title,
            cwd,
            preview: String::new(),
            archived: false,
            created_ms: now,
            updated_ms: now,
            terminal_id: String::new(),
            pane_id: String::new(),
            workspace_id: String::new(),
            agent_name: String::new(),
            subagents: Vec::new(),
            delegation: None,
            acp_selection: None,
            runtime: None,
            git_workspace: None,
            handoff: None,
        }
    }
}
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct Catalog {
    pub revision: u64,
    pub now_ms: i64,
    pub sessions: Vec<Record>,
}

mod watch;
pub use watch::{
    CatalogWatch, HistoryInterest, SwarmInterest, TerminalInterest, WorkspaceInterest,
    WorkspaceSnapshot,
};

const CATALOG_READ_HEADER: &[u8] = b"kite-catalog-v1\n";
const MAX_CATALOG_RESPONSE: usize = 4 * 1024 * 1024;

/// The last complete read on one connection. Local updates to the session book
/// and partial write receipts cannot become the basis for a conditional read.
#[derive(Default)]
pub struct CatalogCache {
    pushed: Option<Catalog>,
    snapshot: Option<(String, Catalog)>,
}

impl CatalogCache {
    /// One attempt may use the pushed snapshot. A CAS conflict always re-reads.
    pub fn use_pushed(&mut self, catalog: Catalog) {
        self.pushed = Some(catalog);
    }
    fn stamp(&self) -> &str {
        self.snapshot.as_ref().map_or("", |(stamp, _)| stamp)
    }

    fn decode(&mut self, output: &[u8]) -> Result<Catalog, Error> {
        let Some(response) = output.strip_prefix(CATALOG_READ_HEADER) else {
            self.snapshot = None;
            return Err(Error::Invalid("session catalog header"));
        };
        let mut parts = response.splitn(3, |byte| *byte == b'\n');
        let stamp = parts
            .next()
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .filter(|stamp| stamp.len() == 64 && stamp.bytes().all(|b| b.is_ascii_hexdigit()))
            .ok_or(Error::Invalid("session catalog stamp"))?;
        let now_ms = parts
            .next()
            .and_then(|bytes| std::str::from_utf8(bytes).ok())
            .and_then(|timestamp| timestamp.parse::<i64>().ok())
            .ok_or(Error::Invalid("session catalog timestamp"))?;
        let body = parts.next().ok_or(Error::Invalid("session catalog body"))?;
        if body.is_empty() {
            let (_, snapshot) = self
                .snapshot
                .as_ref()
                .filter(|(known, _)| known == stamp)
                .ok_or(Error::Invalid(
                    "session catalog response without a matching snapshot",
                ))?;
            return Ok(Catalog {
                now_ms,
                ..snapshot.clone()
            });
        }
        if !body.starts_with(&[0x1f, 0x8b]) {
            self.snapshot = None;
            return Err(Error::Invalid("session catalog compression"));
        }
        let mut json = Vec::new();
        flate2::read::GzDecoder::new(body)
            .take(MAX_CATALOG_RESPONSE as u64 + 1)
            .read_to_end(&mut json)?;
        if json.len() > MAX_CATALOG_RESPONSE {
            return Err(Error::Invalid("session catalog response too large"));
        }
        let catalog: Catalog = serde_json::from_slice(&json)?;
        if catalog.now_ms != now_ms {
            return Err(Error::Invalid("session catalog timestamp mismatch"));
        }
        self.snapshot = Some((stamp.to_owned(), catalog.clone()));
        Ok(catalog)
    }
}

/// Normalize a user-supplied manual session title: replace control characters with spaces,
/// collapse whitespace, and cap at 48 graphemes without stripping valid characters
/// such as `.`, `@mentions`, `/slashes`, or markdown symbols (B-12, matches `catalog.ts`).
pub fn normalize_manual_title(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_ws = true;
    for ch in raw.chars() {
        if ch.is_control() || ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            out.push(ch);
            prev_ws = false;
        }
    }
    crate::tool_activity::take_graphemes(out.trim(), 48)
        .trim()
        .to_owned()
}

/// Clean a user's first message or manual title into a single-line title ≤ 48 graphemes:
/// strips `/skill` and `$skill` tokens, `@mentions`, markdown headings/bullets/formatting/links/fences,
/// attachment names, surrounding quotes, and control characters, then collapses whitespace.
pub fn sanitize_provisional_title(raw: &str) -> String {
    let mut in_fence = false;
    let mut chosen = String::new();

    for raw_line in raw.lines() {
        let trimmed = raw_line.trim();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || trimmed.is_empty() {
            continue;
        }
        let cleaned = clean_title_line(trimmed);
        if !cleaned.is_empty() {
            chosen = cleaned;
            break;
        }
    }

    if chosen.is_empty() {
        chosen = clean_title_line(raw);
    }

    crate::tool_activity::take_graphemes(&chosen, 48)
        .trim()
        .to_owned()
}

fn clean_title_line(line: &str) -> String {
    let no_ctrl: String = line
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
        .collect();
    let mut s = no_ctrl.trim().to_owned();
    // Strip markdown heading markers, blockquotes, and list prefixes.
    loop {
        let prev = s.clone();
        s = s.trim_start_matches(['#', '>']).trim_start().to_owned();
        if let Some(rest) = s
            .strip_prefix("- ")
            .or_else(|| s.strip_prefix("* "))
            .or_else(|| s.strip_prefix("+ "))
        {
            s = rest.trim_start().to_owned();
        } else if let Some((num, rest)) = s.split_once(". ")
            && !num.is_empty()
            && num.len() <= 3
            && num.bytes().all(|b| b.is_ascii_digit())
        {
            s = rest.trim_start().to_owned();
        }
        if s == prev {
            break;
        }
    }
    // Unwrap markdown links `[label](url)` -> `label`.
    while let Some(open) = s.find('[') {
        if let Some(mid) = s[open + 1..].find("](") {
            let label_end = open + 1 + mid;
            if let Some(close) = s[label_end + 2..].find(')') {
                let close_abs = label_end + 2 + close;
                let label = s[open + 1..label_end].to_owned();
                s.replace_range(open..=close_abs, &label);
                continue;
            }
        }
        break;
    }
    // Strip inline markdown formatting markers.
    let s = s.replace("**", "").replace("__", "").replace('`', "");
    // Drop leading `/skill`, `$skill`, `@mention` tokens and bare attachment filenames.
    let mut tokens: Vec<&str> = Vec::new();
    let mut leading = true;
    for tok in s.split_whitespace() {
        let stripped_edge = tok.trim_matches(|c: char| matches!(c, ',' | ';' | ':' | '，' | '：'));
        if stripped_edge.is_empty() {
            continue;
        }
        let is_skill_or_mention = (stripped_edge.starts_with('/')
            || stripped_edge.starts_with('$')
            || stripped_edge.starts_with('@'))
            && stripped_edge.len() > 1
            && stripped_edge[1..].bytes().all(|b| {
                b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'/' | b':')
            });
        if is_skill_or_mention && (leading || stripped_edge.starts_with('@')) {
            continue;
        }
        let lower = stripped_edge.to_ascii_lowercase();
        let is_attachment_token = matches!(
            lower.rsplit_once('.').map(|(_, ext)| ext),
            Some("png" | "jpg" | "jpeg" | "gif" | "webp" | "heic" | "pdf" | "svg")
        ) && !stripped_edge.contains(' ');
        if is_attachment_token && leading {
            continue;
        }
        leading = false;
        tokens.push(tok);
    }
    let joined = tokens.join(" ");
    joined
        .trim()
        .trim_matches(|c: char| matches!(c, '"' | '\'' | '“' | '”' | '‘' | '’' | '《' | '》'))
        .trim()
        .to_owned()
}

pub struct Repository<'a> {
    ssh: &'a Session,
}
impl<'a> Repository<'a> {
    pub fn new(ssh: &'a Session) -> Self {
        Self { ssh }
    }
    pub async fn read(&self) -> Result<Catalog, Error> {
        self.read_cached(&mut CatalogCache::default()).await
    }
    async fn read_cached(&self, cache: &mut CatalogCache) -> Result<Catalog, Error> {
        let command = composer::helper_command(&format!(
            "catalog-read --compressed --name {}",
            composer::quote(cache.stamp()),
        ));
        let output = self.ssh.exec(&command, &[]).await?;
        if output.exit_status != Some(0) {
            return Err(Error::Remote("session catalog unavailable".into()));
        }
        let result = cache.decode(&output.stdout);
        if result.is_err() {
            cache.snapshot = None;
        }
        result
    }
    pub async fn change<T>(
        &self,
        change: impl FnMut(&mut Vec<Record>, i64) -> Result<T, Error>,
    ) -> Result<(Catalog, T), Error> {
        self.change_cached(&mut CatalogCache::default(), change)
            .await
    }
    async fn change_cached<T>(
        &self,
        cache: &mut CatalogCache,
        mut change: impl FnMut(&mut Vec<Record>, i64) -> Result<T, Error>,
    ) -> Result<(Catalog, T), Error> {
        for _ in 0..4 {
            let mut catalog = match cache.pushed.take() {
                Some(catalog) => catalog,
                None => self.read_cached(cache).await?,
            };
            let original = catalog.sessions.clone();
            let value = change(&mut catalog.sessions, catalog.now_ms)?;
            if original == catalog.sessions {
                return Ok((catalog, value));
            }
            if catalog.sessions.len() > 1024 {
                return Err(Error::Invalid("session catalog capacity"));
            }
            let payload = serde_json::to_vec(&catalog)?;
            if payload.len() > 1024 * 1024 {
                return Err(Error::Invalid("session catalog size"));
            }
            let output = self
                .ssh
                .exec(&composer::helper_command("catalog-write"), &payload)
                .await?;
            if output.exit_status != Some(0) {
                return Err(Error::Remote("session catalog write failed".into()));
            }
            let response: serde_json::Value = serde_json::from_slice(&output.stdout)?;
            if response["conflict"] == true {
                continue;
            }
            return Ok((serde_json::from_value(response)?, value));
        }
        Err(Error::Conflict)
    }
    pub async fn observe(&self, agents: &[Agent]) -> Result<Catalog, Error> {
        self.observe_cached(agents, &mut CatalogCache::default())
            .await
    }
    pub async fn observe_cached(
        &self,
        agents: &[Agent],
        cache: &mut CatalogCache,
    ) -> Result<Catalog, Error> {
        self.change_cached(cache, |records, now| {
            for agent in agents {
                let Some(reference) = agent.agent_session.as_ref().filter(|r| {
                    crate::providers::registered(&r.agent)
                        && (!crate::providers::harness_owner(&r.agent)
                            || r.source == "kite:harness")
                }) else {
                    continue;
                };
                let index = records.iter().position(|r| r.matches(agent));
                let record = if let Some(index) = index {
                    &mut records[index]
                } else {
                    let mut record = Record::draft(
                        history::key(reference),
                        reference.agent.clone(),
                        agent.name.clone().unwrap_or_default(),
                        agent.cwd.clone(),
                        now,
                    );
                    record.automatic_title = false;
                    records.push(record);
                    records.last_mut().expect("record inserted")
                };
                if record.reference.as_ref().is_none_or(|old| old != reference) {
                    record.reference = Some(reference.clone());
                }
                record.terminal_id = agent.terminal_id.clone();
                record.pane_id = agent.pane_id.clone();
                record.workspace_id = agent.workspace_id.clone();
                record.agent_name = agent.name.clone().unwrap_or_default();
                record.runtime = runtime_from_agent(agent, record.runtime.as_ref());
                if let Some(children) = &agent.subagents {
                    record.subagents = children.iter().cloned().map(Into::into).collect();
                }
                if record.cwd.is_none() {
                    record.cwd = agent.cwd.clone();
                }
            }
            Ok(())
        })
        .await
        .map(|(c, ())| c)
    }
    pub async fn archive(&self, id: &str, archived: bool) -> Result<(Record, u64), Error> {
        #[derive(Deserialize)]
        struct Receipt {
            record: Record,
            revision: u64,
        }
        let flag = if archived { "true" } else { "false" };
        let cmd = composer::helper_command(&format!(
            "catalog-archive --id {} --archived {}",
            composer::quote(id),
            flag
        ));
        let out = self.ssh.exec(&cmd, &[]).await?;
        if out.exit_status != Some(0) || out.stdout.len() > MAX_CATALOG_RESPONSE {
            let details = String::from_utf8_lossy(&out.stderr);
            let details = details.trim();
            return Err(Error::Remote(if details.is_empty() {
                "session archive failed".into()
            } else {
                details.chars().take(512).collect()
            }));
        }
        let Some(receipt) = serde_json::from_slice::<Option<Receipt>>(&out.stdout)? else {
            return Err(Error::Invalid("session unavailable"));
        };
        if receipt.record.id != id || receipt.record.archived != archived {
            return Err(Error::Invalid("session archive identity"));
        }
        Ok((receipt.record, receipt.revision))
    }
    pub async fn archive_and_release(
        &self,
        id: &str,
        terminal_path: &str,
    ) -> Result<Catalog, Error> {
        let output = self
            .ssh
            .exec(
                &composer::helper_command(&format!(
                    "session-archive-release --id {} --terminal-path {}",
                    composer::quote(id),
                    composer::quote(terminal_path),
                )),
                &[],
            )
            .await?;
        if output.exit_status != Some(0) || output.stdout.len() > 1024 * 1024 {
            return Err(Error::Remote(
                "session archive release failed; refresh sessions before retrying".into(),
            ));
        }
        Ok(serde_json::from_slice(&output.stdout)?)
    }
    pub async fn delete(&self, id: &str, terminal_path: &str) -> Result<Catalog, Error> {
        let output = self
            .ssh
            .exec(
                &composer::helper_command(&format!(
                    "session-delete --id {} --terminal-path {}",
                    composer::quote(id),
                    composer::quote(terminal_path),
                )),
                &[],
            )
            .await?;
        if output.exit_status != Some(0) || output.stdout.len() > 1024 * 1024 {
            let details = String::from_utf8_lossy(&output.stderr);
            let details = details.trim();
            return Err(Error::Remote(if details.is_empty() {
                "session deletion failed; refresh sessions before retrying".into()
            } else {
                details.chars().take(2048).collect()
            }));
        }
        let catalog: Catalog = serde_json::from_slice(&output.stdout)?;
        if catalog.sessions.iter().any(|record| record.id == id) {
            return Err(Error::Remote(
                "host still lists the requested session after deletion. Refresh sessions before retrying."
                    .into(),
            ));
        }
        Ok(catalog)
    }
    pub async fn create(
        &self,
        id: String,
        provider: String,
        title: String,
        cwd: Option<String>,
    ) -> Result<Catalog, Error> {
        self.create_with_handoff(id, provider, title, cwd, None)
            .await
    }
    pub async fn create_with_handoff(
        &self,
        id: String,
        provider: String,
        title: String,
        cwd: Option<String>,
        handoff: Option<SessionHandoffOrigin>,
    ) -> Result<Catalog, Error> {
        if !crate::providers::registered(&provider) || title.len() > 512 {
            return Err(Error::Invalid("session parameters"));
        }
        self.change(|records, now| {
            if !records.iter().any(|r| r.id == id) {
                let mut record = Record::draft(
                    id.clone(),
                    provider.clone(),
                    title.clone(),
                    cwd.clone(),
                    now,
                );
                if let Some(mut origin) = handoff.clone() {
                    if origin.handed_off_at_ms <= 0 {
                        origin.handed_off_at_ms = now;
                    }
                    record.handoff = Some(origin);
                }
                records.push(record);
            }
            Ok(())
        })
        .await
        .map(|(c, ())| c)
    }
    /// The host merges the preview into the latest record under its catalog lock.
    /// `touch_activity` must be true only for genuine new turns (e.g. sent prompts),
    /// never for history view/refresh preview syncs.
    pub async fn note_record(
        &self,
        id: &str,
        text: &str,
        first_user: bool,
        touch_activity: bool,
    ) -> Result<Option<(Record, u64)>, Error> {
        #[derive(Deserialize)]
        struct Receipt {
            record: Record,
            revision: u64,
        }
        let preview: String = text.trim().chars().take(120).collect();
        let title = if first_user && !preview.is_empty() {
            let cleaned = sanitize_provisional_title(text);
            (!cleaned.is_empty()).then_some(cleaned)
        } else {
            None
        };
        let body = serde_json::to_vec(&serde_json::json!({
            "preview": preview,
            "title": title,
            "activity": touch_activity,
        }))?;
        let cmd = composer::helper_command(&format!("catalog-note --id {}", composer::quote(id)));
        let out = self.ssh.exec(&cmd, &body).await?;
        if out.exit_status != Some(0) || out.stdout.len() > MAX_CATALOG_RESPONSE {
            return Err(Error::Remote("session preview update failed".into()));
        }
        let Some(receipt) = serde_json::from_slice::<Option<Receipt>>(&out.stdout)? else {
            return Ok(None);
        };
        if receipt.record.id != id {
            return Err(Error::Invalid("session preview identity"));
        }
        Ok(Some((receipt.record, receipt.revision)))
    }
    pub async fn rename(&self, id: &str, title: &str) -> Result<Option<(Record, u64)>, Error> {
        #[derive(Deserialize)]
        struct Receipt {
            record: Record,
            revision: u64,
        }
        let cleaned = normalize_manual_title(title);
        if cleaned.is_empty() {
            return Err(Error::Invalid("session title cannot be empty"));
        }
        let body = serde_json::to_vec(&serde_json::json!({"title": cleaned}))?;
        let cmd = composer::helper_command(&format!("catalog-rename --id {}", composer::quote(id)));
        let out = self.ssh.exec(&cmd, &body).await?;
        if out.exit_status != Some(0) || out.stdout.len() > MAX_CATALOG_RESPONSE {
            let details = String::from_utf8_lossy(&out.stderr);
            let details = details.trim();
            return Err(Error::Remote(if details.is_empty() {
                "session rename failed".into()
            } else {
                details.chars().take(512).collect()
            }));
        }
        let Some(receipt) = serde_json::from_slice::<Option<Receipt>>(&out.stdout)? else {
            return Ok(None);
        };
        if receipt.record.id != id {
            return Err(Error::Invalid("session rename identity"));
        }
        Ok(Some((receipt.record, receipt.revision)))
    }
    pub async fn create_and_open(
        &self,
        id: String,
        provider: String,
        title: String,
        cwd: Option<String>,
        handoff: Option<SessionHandoffOrigin>,
        terminal_path: &str,
    ) -> Result<OpenedSession, Error> {
        if !crate::providers::registered(&provider) || title.len() > 512 {
            return Err(Error::Invalid("session parameters"));
        }
        let payload = serde_json::to_vec(&serde_json::json!({
            "id": id,
            "provider": provider,
            "title": title,
            "cwd": cwd,
            "handoff": handoff,
        }))?;
        // Provider initialization has its own deadline. Let its error arrive over SSH.
        let result = self
            .ssh
            .exec_with_timeout(
                &composer::helper_command(&format!(
                    "session-create-open --terminal-path {}",
                    composer::quote(terminal_path)
                )),
                &payload,
                Duration::from_secs(90),
            )
            .await?;
        if result.exit_status != Some(0) {
            return Err(Error::Remote(
                String::from_utf8_lossy(&result.stderr)
                    .trim()
                    .chars()
                    .take(2048)
                    .collect(),
            ));
        }
        Ok(serde_json::from_slice(&result.stdout)?)
    }
    pub async fn open(&self, id: &str, terminal_path: &str) -> Result<OpenedSession, Error> {
        // Provider initialization has its own deadline. Let its error arrive over SSH.
        let result = self
            .ssh
            .exec_with_timeout(
                &composer::helper_command(&format!(
                    "session-open --id {} --terminal-path {}",
                    composer::quote(id),
                    composer::quote(terminal_path)
                )),
                &[],
                Duration::from_secs(90),
            )
            .await?;
        if result.exit_status != Some(0) {
            return Err(Error::Remote(
                String::from_utf8_lossy(&result.stderr)
                    .trim()
                    .chars()
                    .take(2048)
                    .collect(),
            ));
        }
        Ok(serde_json::from_slice(&result.stdout)?)
    }
    pub async fn resume(&self, id: &str, terminal_path: &str) -> Result<Agent, Error> {
        self.open(id, terminal_path)
            .await
            .map(|opened| opened.agent)
    }
}

#[derive(Debug, Clone, Deserialize)]
pub struct OpenedSession {
    pub agent: Agent,
    pub record: Record,
    pub revision: u64,
}

#[cfg(test)]
mod tests {
    fn encode_catalog_frame(catalog: &str, stamp: &str, known: &str, now_ms: i64) -> Vec<u8> {
        use std::io::Write;
        let mut frame = format!("kite-catalog-v1\n{stamp}\n{now_ms}\n").into_bytes();
        if stamp != known {
            let mut encoder =
                flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
            encoder.write_all(catalog.as_bytes()).unwrap();
            frame.extend(encoder.finish().unwrap());
        }
        frame
    }

    #[test]
    fn catalog_cache_decodes_compressed_and_unchanged_frames_and_rejects_missing_snapshot() {
        let mut cache = CatalogCache::default();
        let record = Record::draft(
            "saved".into(),
            "codex".into(),
            "\"now_ms\": 0".into(),
            None,
            1,
        );
        let records = serde_json::to_string(std::slice::from_ref(&record)).unwrap();
        let stamp_a = "a".repeat(64);
        let stamp_b = "b".repeat(64);
        let initial_json =
            format!(r#"{{"version":1,"revision":7,"sessions":{records},"now_ms":100}}"#);
        let initial = encode_catalog_frame(&initial_json, &stamp_a, "", 100);
        assert!(initial.starts_with(CATALOG_READ_HEADER));
        assert_eq!(
            cache.decode(&initial).unwrap().sessions,
            vec![record.clone()]
        );

        let stable = encode_catalog_frame(&initial_json, &stamp_a, cache.stamp(), 200);
        assert!(stable.len() < 100);
        let current = cache.decode(&stable).unwrap();
        assert_eq!(current.sessions, vec![record.clone()]);
        assert_eq!(current.now_ms, 200);
        assert!(CatalogCache::default().decode(&stable).is_err());

        let archived = Record {
            archived: true,
            ..record
        };
        let archived_records = serde_json::to_string(std::slice::from_ref(&archived)).unwrap();
        let next_json =
            format!(r#"{{"version":1,"revision":8,"sessions":{archived_records},"now_ms":300}}"#);
        let next = encode_catalog_frame(&next_json, &stamp_b, cache.stamp(), 300);
        assert_eq!(cache.decode(&next).unwrap().sessions, vec![archived]);
    }

    #[test]
    fn sanitize_provisional_title_strips_skills_mentions_markdown_and_caps_48_graphemes() {
        assert_eq!(
            sanitize_provisional_title(
                "/kite $report @user **修复** `unread` [计数](https://x.test)"
            ),
            "修复 unread 计数"
        );
        assert_eq!(
            sanitize_provisional_title("```rust\nfn main() {}\n```\n# 排查自动标题问题\n详细内容"),
            "排查自动标题问题"
        );
        assert_eq!(
            sanitize_provisional_title("screenshot.png 帮我看下这个报错"),
            "帮我看下这个报错"
        );
        let sixty = "一二三四五六七八九十".repeat(6);
        let capped = sanitize_provisional_title(&sixty);
        assert_eq!(crate::tool_activity::grapheme_count(&capped), 48);
        assert_eq!(sanitize_provisional_title("   \n\t  "), "");
    }

    #[test]
    fn catalog_cache_rejects_unframed_and_uncompressed_responses() {
        let bare = br#"{"version":1,"revision":1,"now_ms":100,"sessions":[]}"#;
        assert!(matches!(
            CatalogCache::default().decode(bare),
            Err(Error::Invalid("session catalog header"))
        ));

        let uncompressed_frame = format!(
            "kite-catalog-v1\n{}\n100\n{{\"version\":1,\"revision\":1,\"now_ms\":100,\"sessions\":[]}}",
            "a".repeat(64)
        );
        assert!(matches!(
            CatalogCache::default().decode(uncompressed_frame.as_bytes()),
            Err(Error::Invalid("session catalog compression"))
        ));
    }

    #[test]
    fn compressed_catalog_read_preserves_the_original_response_limit() {
        use std::io::Write;
        let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        encoder
            .write_all(&vec![b' '; MAX_CATALOG_RESPONSE + 1])
            .unwrap();
        let mut response = format!("kite-catalog-v1\n{}\n100\n", "0".repeat(64)).into_bytes();
        response.extend(encoder.finish().unwrap());
        assert!(matches!(
            CatalogCache::default().decode(&response),
            Err(Error::Invalid("session catalog response too large"))
        ));
    }

    #[test]
    fn delegation_round_trips_and_older_records_remain_top_level() {
        use super::*;
        let draft = Record::draft("child".into(), "ply".into(), String::new(), None, 0);
        let mut wire = serde_json::to_value(draft).unwrap();
        assert!(wire.get("delegation").is_none());
        let old: Record = serde_json::from_value(wire.clone()).unwrap();
        assert!(old.delegation.is_none());
        let delegation = serde_json::json!({
            "parent": {"machine": "remote", "sessionId": "opaque-parent", "provider": "claude"},
            "policy": "human_in_the_loop", "label": "Build", "writeLock": true,
            "worktreeIsolated": false
        });
        wire["delegation"] = delegation.clone();
        let row: Record = serde_json::from_value(wire).unwrap();
        assert_eq!(serde_json::to_value(row).unwrap()["delegation"], delegation);
    }
    use super::*;
    #[test]
    fn older_draft_records_accept_missing_and_null_terminal_fields() {
        let wire = serde_json::json!({
            "id": "draft",
            "provider": "antigravity",
            "reference": null,
            "title": "Pending",
            "created_ms": 1,
            "updated_ms": 2,
            "terminal_id": null
        });
        let draft: Record = serde_json::from_value(wire).unwrap();
        assert!(draft.terminal_id.is_empty());
        assert!(draft.pane_id.is_empty());
        assert!(draft.workspace_id.is_empty());
        assert!(draft.agent_name.is_empty());
    }
    #[test]
    fn unavailable_runtime_does_not_hide_history_or_mask_malformed_known_attachments() {
        let mut wire = serde_json::json!({
            "id":"saved", "provider":"codex", "created_ms":1, "updated_ms":2,
            "reference":{"source":"kite:codex","agent":"codex","kind":"id","value":"original"},
            "runtime":{"backend":"retired","handle":"unused"},
            "archived":true
        });
        let saved: Record = serde_json::from_value(wire.clone()).unwrap();
        assert!(saved.runtime.is_none() && saved.archived);
        assert_eq!(saved.reference.unwrap().value, "original");
        wire["runtime"] = serde_json::json!({"backend":"herdr_core"});
        assert!(serde_json::from_value::<Record>(wire).is_err());
    }

    #[test]
    fn provider_is_part_of_session_identity_and_drafts_are_not_provider_history() {
        let a = AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "same".into(),
        };
        let mut b = a.clone();
        b.agent = "claude".into();
        assert_ne!(history::key(&a), history::key(&b));
        let draft = Record::draft("draft".into(), "claude".into(), "".into(), None, 5);
        assert!(draft.reference.is_none() && !draft.archived && draft.automatic_title);
    }

    #[test]
    fn runtime_and_git_workspace_round_trip_and_cross_source_match_preserves_record_id() {
        let mut record = Record::draft(
            history::key(&AgentSession {
                source: "kite:codex".into(),
                agent: "codex".into(),
                kind: "id".into(),
                value: "thr-77".into(),
            }),
            "codex".into(),
            "Migration".into(),
            Some("/home/user/Kite".into()),
            10,
        );
        let original_id = record.id.clone();
        record.reference = Some(AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "thr-77".into(),
        });
        record.runtime = Some(RuntimeAttachment {
            backend: RuntimeBackend::HerdrCore,
            handle: "t1".into(),
            workspace_id: Some("default".into()),
            owner_id: Some("owner-1".into()),
        });
        record.git_workspace = Some(GitWorkspace {
            repo_name: "Kite".into(),
            repo_root: "/home/user/Kite".into(),
            branch: "feat/wave2".into(),
            linked: true,
            write_locked: true,
        });

        let wire = serde_json::to_value(&record).unwrap();
        assert_eq!(wire["runtime"]["backend"], "herdr_core");
        assert_eq!(wire["runtime"]["handle"], "t1");
        assert_eq!(wire["git_workspace"]["branch"], "feat/wave2");
        let restored: Record = serde_json::from_value(wire).unwrap();
        assert_eq!(restored, record);

        let hc_agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id": "hc:t1",
            "agent": "codex",
            "agent_status": "idle",
            "workspace_id": "default",
            "tab_id": "default:t1",
            "pane_id": "t1",
            "revision": 2,
            "agent_session": {
                "source": "kite:codex",
                "agent": "codex",
                "kind": "id",
                "value": "thr-77"
            }
        }))
        .unwrap();
        assert!(restored.matches(&hc_agent));
        let mut moved = hc_agent.clone();
        moved.pane_id = "codex:22222222-3333-4444-5555-666666666666".into();
        moved.terminal_id = moved.pane_id.clone();
        assert_eq!(
            runtime_from_agent(&moved, None).unwrap().backend,
            RuntimeBackend::Direct
        );
        moved.pane_id = "unsupported".into();
        moved.terminal_id.clear();
        assert!(runtime_from_agent(&moved, None).is_none());
        assert_eq!(restored.id, original_id);

        let wrong_provider: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id": "hc:t2",
            "agent": "claude",
            "agent_status": "idle",
            "workspace_id": "default",
            "tab_id": "default:t2",
            "pane_id": "t2",
            "revision": 2,
            "agent_session": {
                "source": "kite:claude",
                "agent": "claude",
                "kind": "id",
                "value": "thr-77"
            }
        }))
        .unwrap();
        assert!(!restored.matches(&wrong_provider));
    }

    #[test]
    fn delegation_auto_inherited_from_parent_and_handoff_origin_round_trip() {
        let mut record = Record::draft(
            "handed-off".into(),
            "claude".into(),
            "Continue Wave 3".into(),
            Some("/home/user/Kite".into()),
            100,
        );
        record.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "wen-h255".into(),
                session_id: "root-1".into(),
                provider: Some("codex".into()),
            }),
            spawned_by: None,
            label: Some("Implement".into()),
            role: Some("builder".into()),
            policy: DelegationPolicy::Auto,
            worktree_isolated: Some(true),
            write_lock: Some(true),
            inherited_from_parent: Some(true),
        });
        record.handoff = Some(SessionHandoffOrigin {
            from_host_id: Some("host-a".into()),
            from_machine: Some("wen-h255".into()),
            from_session_id: "src-session".into(),
            from_provider: "codex".into(),
            from_title: Some("Original Task".into()),
            handed_off_at_ms: 1733640000123,
        });
        let wire = serde_json::to_value(&record).unwrap();
        assert_eq!(wire["delegation"]["policy"], "auto");
        assert_eq!(wire["delegation"]["inheritedFromParent"], true);
        assert_eq!(wire["handoff"]["from_host_id"], "host-a");
        assert_eq!(wire["handoff"]["from_machine"], "wen-h255");
        assert_eq!(wire["handoff"]["from_session_id"], "src-session");
        assert_eq!(wire["handoff"]["from_provider"], "codex");
        assert_eq!(wire["handoff"]["from_title"], "Original Task");
        assert_eq!(wire["handoff"]["handed_off_at_ms"], 1733640000123i64);
        assert_eq!(DelegationPolicy::Strict.as_wire(), "strict");
        assert_eq!(
            DelegationPolicy::HumanInTheLoop.as_wire(),
            "human_in_the_loop"
        );
        assert_eq!(DelegationPolicy::IsolatedAuto.as_wire(), "isolated_auto");
        assert_eq!(DelegationPolicy::Auto.as_wire(), "auto");

        let restored: Record = serde_json::from_value(wire).unwrap();
        assert_eq!(restored, record);

        // Older records without inheritedFromParent or handoff stay backward compatible.
        let legacy = serde_json::json!({
            "id": "legacy",
            "provider": "codex",
            "reference": null,
            "title": "Legacy",
            "created_ms": 1,
            "updated_ms": 2
        });
        let legacy_record: Record = serde_json::from_value(legacy).unwrap();
        assert!(legacy_record.handoff.is_none());
        assert!(legacy_record.delegation.is_none());
    }

    #[test]
    fn standalone_spawned_by_round_trips_and_stays_top_level() {
        let mut record = Record::draft(
            "standalone-1".into(),
            "antigravity".into(),
            "Side investigation".into(),
            Some("/home/user/Kite".into()),
            200,
        );
        record.delegation = Some(SessionDelegation {
            parent: None,
            spawned_by: Some(SessionParent {
                machine: "wen-mini".into(),
                session_id: "root-1".into(),
                provider: Some("codex".into()),
            }),
            label: Some("Investigate flakiness".into()),
            role: Some("investigator".into()),
            policy: DelegationPolicy::Auto,
            worktree_isolated: None,
            write_lock: Some(true),
            inherited_from_parent: Some(true),
        });
        record.acp_selection = Some(AcpSelection {
            model: Some("example".into()),
            effort: Some("high".into()),
            service_tier: None,
        });
        assert!(!record.is_delegated_child());
        let wire = serde_json::to_value(&record).unwrap();
        assert_eq!(
            wire["acp_selection"],
            serde_json::json!({"model":"example","effort":"high"})
        );
        assert!(wire["delegation"].get("parent").is_none());
        assert_eq!(wire["delegation"]["spawnedBy"]["machine"], "wen-mini");
        assert_eq!(wire["delegation"]["spawnedBy"]["sessionId"], "root-1");
        assert_eq!(wire["delegation"]["spawnedBy"]["provider"], "codex");
        assert_eq!(wire["delegation"]["policy"], "auto");
        assert_eq!(wire["delegation"]["inheritedFromParent"], true);
        let restored: Record = serde_json::from_value(wire).unwrap();
        assert_eq!(restored, record);
        assert!(!restored.is_delegated_child());
    }

    #[test]
    fn pi_harness_session_matches_and_attaches_kite_harness_runtime() {
        let thread = "12345678-1234-1234-1234-123456789abc";
        let reference = AgentSession {
            source: "kite:harness".into(),
            agent: "pi".into(),
            kind: "id".into(),
            value: thread.into(),
        };
        let mut record = Record::draft(
            history::key(&reference),
            "pi".into(),
            "Pi session".into(),
            Some("/home/user/Kite".into()),
            42,
        );
        record.reference = Some(reference.clone());

        let pi_agent: Agent = serde_json::from_value(serde_json::json!({
            "terminal_id": format!("kite-harness-{thread}"),
            "agent": "pi",
            "agent_status": "idle",
            "workspace_id": "kite-harness",
            "tab_id": "kite-harness:1",
            "pane_id": format!("kite-harness-{thread}"),
            "revision": 1,
            "agent_session": {
                "source": "kite:harness",
                "agent": "pi",
                "kind": "id",
                "value": thread
            }
        }))
        .unwrap();
        assert!(record.matches(&pi_agent));
        let runtime = runtime_from_agent(&pi_agent, None).unwrap();
        assert_eq!(runtime.backend, RuntimeBackend::KiteHarness);
        assert_eq!(runtime.handle, format!("kite-harness-{thread}"));
        assert_eq!(runtime.workspace_id.as_deref(), Some("kite-harness"));
    }

    #[test]
    fn opened_session_deserializes_with_optional_record_and_revision() {
        let thread = "12345678-1234-1234-1234-123456789abc";
        let agent = serde_json::json!({
            "terminal_id": "hc:t1",
            "pane_id": "hc:t1",
            "workspace_id": "hc",
            "tab_id": "hc:t1",
            "agent": "codex",
            "agent_status": "idle",
            "revision": 1,
            "interactive_ready": true,
            "agent_session": {
                "source": "kite:codex",
                "agent": "codex",
                "kind": "id",
                "value": thread
            }
        });
        assert!(
            serde_json::from_value::<OpenedSession>(serde_json::json!({ "agent": agent })).is_err(),
            "OpenedSession requires record and revision from matching protocol hosts"
        );

        let record = serde_json::json!({
            "id": "a".repeat(32),
            "provider": "codex",
            "title": "Direct Codex",
            "created_ms": 1,
            "updated_ms": 2,
            "archived": false,
            "pane_id": "hc:t1",
            "terminal_id": "hc:t1",
            "workspace_id": "hc",
            "reference": {
                "source": "kite:codex",
                "agent": "codex",
                "kind": "id",
                "value": thread
            }
        });
        let current: OpenedSession = serde_json::from_value(serde_json::json!({
            "agent": agent,
            "record": record,
            "revision": 7
        }))
        .unwrap();
        assert_eq!(current.agent.pane_id, "hc:t1");
        assert_eq!(current.revision, 7);
        assert_eq!(current.record.id, "a".repeat(32));
        assert!(!current.record.archived);
        assert!(current.record.matches(&current.agent));
    }
}
