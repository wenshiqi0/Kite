use super::*;
use kite_agent::notifications::{Kind, Page};
use serde::{Deserialize, Serialize};
use std::net::{Ipv4Addr, Ipv6Addr};

const MAX_PUSH_REQUEST_BYTES: usize = 16 * 1024;
const MAX_PUSH_ENDPOINT_LEN: usize = 2048;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InboxPendingActionKind {
    Approval,
    Question,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxPendingAction {
    pub host_id: String,
    pub host_label: String,
    pub session_id: String,
    pub session_title: String,
    pub provider: String,
    pub kind: InboxPendingActionKind,
    pub summary: String,
    pub updated_ms: i64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum PushChannel {
    #[serde(rename = "fcm")]
    Fcm,
    #[serde(rename = "ntfy")]
    Ntfy,
    #[serde(rename = "unifiedpush")]
    UnifiedPush,
}
impl PushChannel {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Fcm => "fcm",
            Self::Ntfy => "ntfy",
            Self::UnifiedPush => "unifiedpush",
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PushPrivacyMode {
    #[default]
    Generic,
    Labels,
}
impl PushPrivacyMode {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::Generic => "generic",
            Self::Labels => "labels",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushRegistrationRequest {
    pub device_id: String,
    pub channel: PushChannel,
    pub token: Option<String>,
    pub project_id: String,
    pub endpoint: Option<String>,
    pub privacy_mode: PushPrivacyMode,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PushRegistrationStatus {
    pub configured: bool,
    pub registered: bool,
    pub channel: PushChannel,
    pub privacy_mode: PushPrivacyMode,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct AgentNotice {
    pub id: String,
    pub host_id: String,
    #[serde(default)]
    pub host_label: String,
    pub session_id: String,
    pub title: String,
    pub kind: Kind,
    pub created_ms: i64,
    pub read: bool,
    pub alerted: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interaction: Option<kite_agent::notifications::Interaction>,
    verified: bool,
}
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct NotificationInbox {
    version: u32,
    cursors: BTreeMap<String, String>,
    items: Vec<AgentNotice>,
}
impl Default for NotificationInbox {
    fn default() -> Self {
        Self {
            version: 1,
            cursors: BTreeMap::new(),
            items: Vec::new(),
        }
    }
}
impl AgentNotice {
    fn acknowledge(&mut self, read: bool, alerted: bool) -> bool {
        let changed = (read && !self.read) || (alerted && !self.alerted);
        self.read |= read;
        self.alerted |= alerted;
        changed
    }

    /// The conversation whose runtime this event concerns.
    pub fn conversation(&self) -> ConversationKey {
        ConversationKey::new(&self.host_id, &self.session_id)
    }
}
impl NotificationInbox {
    pub(super) fn prune_children(&mut self, book: &SessionBook) -> bool {
        let prior = self.items.len();
        self.items
            .retain(|item| !book.delegated_child(&item.host_id, &item.session_id));
        prior != self.items.len()
    }

    pub(super) fn prune_host(&mut self, host_id: &str) -> bool {
        let prior = self.items.len();
        self.items.retain(|item| item.host_id != host_id);
        let cursor_removed = self.cursors.remove(host_id).is_some();
        prior != self.items.len() || cursor_removed
    }

    pub(super) fn mark_session_read(&mut self, host_id: &str, session_id: &str) -> bool {
        let mut changed = false;
        for item in &mut self.items {
            if item.host_id == host_id && item.session_id == session_id {
                changed |= item.acknowledge(true, true);
            }
        }
        changed
    }

    /// Reconcile persisted notices against saved hosts, cached catalogs, and active viewer (U1–U5).
    /// - Prunes notices & cursors for removed hosts.
    /// - Prunes delegated child notices.
    /// - Marks notices read/alerted when their host's catalog is known and the session is absent or archived.
    /// - Marks notices read/alerted for the currently visible conversation.
    pub(super) fn reconcile(
        &mut self,
        saved_hosts: &BTreeSet<String>,
        book: &SessionBook,
        viewing: Option<&(String, String)>,
    ) -> bool {
        let prior_items = self.items.len();
        let prior_cursors = self.cursors.len();
        self.items.retain(|item| {
            saved_hosts.contains(&item.host_id)
                && !book.delegated_child(&item.host_id, &item.session_id)
        });
        self.cursors
            .retain(|host_id, _| saved_hosts.contains(host_id));
        let mut changed = self.items.len() != prior_items || self.cursors.len() != prior_cursors;
        for item in &mut self.items {
            if !book.is_active_listable(&item.host_id, &item.session_id) {
                changed |= item.acknowledge(true, true);
            }
            if viewing.is_some_and(|(h, s)| h == &item.host_id && s == &item.session_id) {
                changed |= item.acknowledge(true, true);
            }
        }
        changed
    }

    #[cfg(test)]
    pub(super) fn unread_count(&self) -> u32 {
        self.items
            .iter()
            .filter(|item| !item.read)
            .count()
            .min(u32::MAX as usize) as u32
    }

    pub(super) fn unread_counts_by_session(&self) -> BTreeMap<(String, String), u32> {
        let mut counts = BTreeMap::new();
        for item in &self.items {
            if !item.read && !item.host_id.is_empty() && !item.session_id.is_empty() {
                let entry = counts
                    .entry((item.host_id.clone(), item.session_id.clone()))
                    .or_insert(0u32);
                *entry = entry.saturating_add(1);
            }
        }
        counts
    }
    pub(super) fn valid(&self) -> bool {
        self.version == 1
            && self.items.len() <= 200
            && self.cursors.len() <= 1024
            && self.items.iter().all(|item| {
                item.id
                    .strip_prefix(&format!("{}/", item.host_id))
                    .is_some_and(|id| id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit()))
                    && item.host_id.len() <= 128
                    && item.host_label.len() <= 256
                    && item.session_id.len() <= 128
                    && item.title.len() <= 2048
                    && item.interaction.as_ref().is_none_or(|value| value.valid())
            })
            && self
                .cursors
                .iter()
                .all(|(host, cursor)| host.len() <= 128 && cursor.len() <= 192)
    }
    #[cfg(test)]
    fn ingest(&mut self, host: &str, host_label: &str, page: Page) -> bool {
        self.ingest_with_policy(host, host_label, page, |_| true, |_| false)
    }

    fn ingest_with_policy(
        &mut self,
        host: &str,
        host_label: &str,
        page: Page,
        is_listable: impl Fn(&str) -> bool,
        is_viewing: impl Fn(&str) -> bool,
    ) -> bool {
        let old = self.cursors.get(host).cloned();
        let mut changed = false;
        for event in page.events {
            if event.id.len() != 64 || event.session_id.len() > 128 || event.title.len() > 2048 {
                continue;
            }
            let auto_read = !is_listable(&event.session_id) || is_viewing(&event.session_id);
            let id = format!("{host}/{}", event.id);
            if let Some(item) = self.items.iter_mut().find(|item| item.id == id) {
                if !item.verified {
                    item.session_id = event.session_id;
                    item.title = event.title;
                    item.interaction = event.interaction;
                    item.verified = true;
                    changed = true;
                }
                if auto_read {
                    changed |= item.acknowledge(true, true);
                }
                if !host_label.is_empty() && item.host_label != host_label {
                    item.host_label = host_label.into();
                    changed = true;
                }
                continue;
            }
            self.items.push(AgentNotice {
                id,
                host_id: host.into(),
                host_label: host_label.into(),
                session_id: event.session_id,
                title: event.title,
                kind: event.kind,
                created_ms: event.created_ms,
                read: auto_read,
                alerted: auto_read,
                interaction: event.interaction,
                verified: true,
            });
            changed = true;
        }
        self.items.sort_by_key(|item| item.created_ms);
        if self.items.len() > 200 {
            self.items.drain(..self.items.len() - 200);
        }
        self.cursors.insert(host.into(), page.cursor.clone());
        changed || old.as_deref() != Some(&page.cursor)
    }
}

pub(super) fn resolve_host_label(
    host_id: &str,
    workspaces: &[HostConnection],
    hosts: &[Host],
    machines: &BTreeMap<String, String>,
) -> String {
    workspaces
        .iter()
        .find(|workspace| workspace.host_id == host_id)
        .and_then(|workspace| workspace.machine.as_deref())
        .filter(|name| !name.trim().is_empty())
        .or_else(|| {
            machines
                .get(host_id)
                .map(String::as_str)
                .filter(|name| !name.trim().is_empty())
        })
        .or_else(|| {
            hosts
                .iter()
                .find(|host| host.id == host_id)
                .map(|host| host.host.as_str())
                .filter(|name| !name.trim().is_empty())
        })
        .unwrap_or(host_id)
        .chars()
        .take(256)
        .collect()
}

fn valid_push_id(value: &str, max_len: usize) -> bool {
    !value.is_empty()
        && value.len() <= max_len
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

fn is_loopback_or_tailscale_host(host: &str) -> bool {
    let lower = host.to_ascii_lowercase();
    if lower == "localhost" {
        return true;
    }
    if let Ok(ip) = host.parse::<Ipv4Addr>() {
        let octets = ip.octets();
        return octets[0] == 127 || (octets[0] == 100 && (octets[1] & 0b1100_0000) == 64);
    }
    if let Ok(ip) = host.parse::<Ipv6Addr>() {
        let segs = ip.segments();
        return ip.is_loopback() || (segs[0] == 0xfd7a && segs[1] == 0x115c && segs[2] == 0xa1e0);
    }
    lower.ends_with(".ts.net")
        && lower.len() > ".ts.net".len()
        && !lower.starts_with('.')
        && !lower.contains("..")
}

pub(super) fn validate_push_endpoint(channel: PushChannel, endpoint: &str) -> Result<(), AppError> {
    if endpoint.is_empty()
        || endpoint.len() > MAX_PUSH_ENDPOINT_LEN
        || endpoint.bytes().any(|b| b <= 32 || b == 127)
        || endpoint.contains('#')
    {
        return Err(AppError::State("invalid push endpoint".into()));
    }
    let (https, rest) = if let Some(rest) = endpoint.strip_prefix("https://") {
        (true, rest)
    } else if let Some(rest) = endpoint.strip_prefix("http://") {
        (false, rest)
    } else {
        return Err(AppError::State(
            "push endpoint must use https:// or local/Tailscale http://".into(),
        ));
    };
    let split_at = rest.find(['/', '?']).unwrap_or(rest.len());
    let authority = &rest[..split_at];
    let tail = &rest[split_at..];
    if authority.is_empty() || authority.contains('@') {
        return Err(AppError::State("invalid push endpoint authority".into()));
    }
    let host = if let Some(after_open) = authority.strip_prefix('[') {
        let Some(close) = after_open.find(']') else {
            return Err(AppError::State("invalid IPv6 push endpoint".into()));
        };
        let ipv6 = &after_open[..close];
        if ipv6.parse::<Ipv6Addr>().is_err() {
            return Err(AppError::State("invalid IPv6 push endpoint".into()));
        }
        let port_part = &after_open[close + 1..];
        if !port_part.is_empty() {
            let Some(port) = port_part.strip_prefix(':') else {
                return Err(AppError::State("invalid push endpoint port".into()));
            };
            if port.parse::<u16>().ok().filter(|p| *p > 0).is_none() {
                return Err(AppError::State("invalid push endpoint port".into()));
            }
        }
        ipv6
    } else {
        let mut parts = authority.split(':');
        let host = parts.next().unwrap_or_default();
        if let Some(port) = parts.next()
            && (parts.next().is_some() || port.parse::<u16>().ok().filter(|p| *p > 0).is_none())
        {
            return Err(AppError::State("invalid push endpoint port".into()));
        }
        if host.is_empty()
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".-".contains(&b))
        {
            return Err(AppError::State("invalid push endpoint host".into()));
        }
        host
    };
    if !https && !is_loopback_or_tailscale_host(host) {
        return Err(AppError::State(
            "http:// push endpoint is only allowed for loopback or Tailscale hosts".into(),
        ));
    }
    if channel == PushChannel::Ntfy {
        let path = tail
            .strip_prefix('/')
            .map(|p| p.split('?').next().unwrap_or_default())
            .unwrap_or_default();
        if !path.split('/').any(|segment| !segment.is_empty()) {
            return Err(AppError::State(
                "ntfy push endpoint requires a non-empty topic path".into(),
            ));
        }
    }
    Ok(())
}

pub(crate) fn build_push_register_payload(
    host_id: &str,
    request: &PushRegistrationRequest,
) -> Result<Vec<u8>, AppError> {
    if !valid_push_id(&request.device_id, 128) || !valid_push_id(host_id, 128) {
        return Err(AppError::State("invalid push registration".into()));
    }
    let body = match request.channel {
        PushChannel::Fcm => {
            if let Some(token) = request.token.as_deref() {
                if token.len() < 8
                    || token.len() > 4096
                    || token.bytes().any(|b| b <= 32)
                    || !valid_push_id(&request.project_id, 63)
                {
                    return Err(AppError::State("invalid push registration".into()));
                }
            } else if request.project_id.len() > 63 {
                return Err(AppError::State("invalid push registration".into()));
            }
            serde_json::json!({
                "device_id": request.device_id,
                "host_id": host_id,
                "channel": request.channel.as_wire(),
                "token": request.token,
                "project_id": request.project_id,
                "privacy_mode": request.privacy_mode.as_wire(),
            })
        }
        PushChannel::Ntfy | PushChannel::UnifiedPush => {
            if let Some(endpoint) = request.endpoint.as_deref() {
                validate_push_endpoint(request.channel, endpoint)?;
            }
            serde_json::json!({
                "device_id": request.device_id,
                "host_id": host_id,
                "channel": request.channel.as_wire(),
                "endpoint": request.endpoint,
                "privacy_mode": request.privacy_mode.as_wire(),
            })
        }
    };
    let mut bytes = serde_json::to_vec(&body).map_err(|e| AppError::State(e.to_string()))?;
    bytes.push(b'\n');
    if bytes.len() > MAX_PUSH_REQUEST_BYTES {
        return Err(AppError::State(
            "push registration request too large".into(),
        ));
    }
    Ok(bytes)
}

#[derive(Deserialize)]
struct OutboundPushPayload {
    version: u32,
    kite_notice_id: String,
    kind: Kind,
    host_id: String,
    session_id: String,
    created_ms: i64,
    #[serde(default)]
    session_title: Option<String>,
}

impl AppCore {
    pub(super) fn host_label(&self, host_id: &str) -> String {
        let machines = lock(&self.session_book).machines.clone();
        let hosts = lock(&self.store)
            .as_ref()
            .map(|s| s.data().hosts.clone())
            .unwrap_or_default();
        let state = lock(&self.state);
        if state.snapshot.selected_host.as_deref() == Some(host_id)
            && let Some(name) = state
                .snapshot
                .machine
                .as_deref()
                .filter(|n| !n.trim().is_empty())
        {
            return name.chars().take(256).collect();
        }
        resolve_host_label(host_id, &[], &hosts, &machines)
    }

    fn saved_host_ids(&self) -> Option<BTreeSet<String>> {
        lock(&self.store)
            .as_ref()
            .map(|store| store.data().hosts.iter().map(|h| h.id.clone()).collect())
    }

    pub(super) fn compute_listable_unread_total_from_map(
        &self,
        unread_by_session: &BTreeMap<(String, String), u32>,
    ) -> u32 {
        let saved_hosts = self.saved_host_ids();
        let book = lock(&self.session_book);
        let hosts = saved_hosts.unwrap_or_else(|| book.catalogs.keys().cloned().collect());
        book.listable_unread_total_from_map(&hosts, unread_by_session)
    }

    pub(super) fn apply_unread_projection(&self, snapshot: &mut Snapshot) {
        let unread_by_session = lock(&self.notifications).unread_counts_by_session();
        let host_saved = snapshot.selected_host.as_deref().is_some_and(|host| {
            snapshot.hosts.is_empty() || snapshot.hosts.iter().any(|h| h.id == host)
        });
        if let Some(host_id) = snapshot.selected_host.clone() {
            for session in &mut snapshot.sessions {
                session.unread_count =
                    if host_saved && !session.archived && !session.delegated_child {
                        unread_by_session
                            .get(&(host_id.clone(), session.id.clone()))
                            .copied()
                            .unwrap_or(0)
                    } else {
                        0
                    };
            }
        }
        let saved_hosts: BTreeSet<String> = snapshot.hosts.iter().map(|h| h.id.clone()).collect();
        let total = {
            let book = lock(&self.session_book);
            let hosts = if saved_hosts.is_empty() {
                book.catalogs.keys().cloned().collect()
            } else {
                saved_hosts
            };
            book.listable_unread_total_from_map(&hosts, &unread_by_session)
        };
        self.unread_notifications.store(total, Ordering::SeqCst);
        snapshot.unread_total = total;
    }

    fn is_viewing(&self, host_id: &str, session_id: &str) -> bool {
        lock(&self.viewing_conversation)
            .as_ref()
            .is_some_and(|(h, s)| h == host_id && s == session_id)
    }

    /// Reconcile persisted notices against saved hosts, cached catalogs, and active viewer (U1–U5).
    pub(super) fn reconcile_notices(&self) -> Result<(), AppError> {
        let saved_hosts = self.saved_host_ids();
        let viewing = lock(&self.viewing_conversation).clone();
        // Snapshot SessionBook and release its lock before acquiring notification locks.
        // Strict lock order everywhere: `notifications_write_lock -> notifications -> store`.
        let book = lock(&self.session_book).clone();
        let _write = self.persister.lock_notifications_write();
        let mut inbox = lock(&self.notifications);
        let mut next = inbox.clone();
        let changed = if let Some(saved) = &saved_hosts {
            next.reconcile(saved, &book, viewing.as_ref())
        } else {
            let mut changed = next.prune_children(&book);
            for item in &mut next.items {
                if !book.is_active_listable(&item.host_id, &item.session_id) {
                    changed |= item.acknowledge(true, true);
                }
                if viewing
                    .as_ref()
                    .is_some_and(|(h, s)| h == &item.host_id && s == &item.session_id)
                {
                    changed |= item.acknowledge(true, true);
                }
            }
            changed
        };
        let hosts_for_total =
            saved_hosts.unwrap_or_else(|| book.catalogs.keys().cloned().collect());
        let unread = book.listable_unread_total(&hosts_for_total, &next);
        let prev_unread = self.unread_notifications.swap(unread, Ordering::SeqCst);
        if changed {
            if self.notification_ready.load(Ordering::SeqCst) {
                self.save_notifications_locked(&_write, &next)?;
            }
            *inbox = next;
        }
        drop(inbox);
        drop(_write);
        if changed || prev_unread != unread {
            self.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
        }
        Ok(())
    }

    pub(super) fn clear_session_notices_in_memory(
        &self,
        host_id: &str,
        session_id: &str,
    ) -> Option<u64> {
        let (unread_map, dirty_seq) = {
            let mut inbox = lock(&self.notifications);
            if !inbox.mark_session_read(host_id, session_id) {
                return None;
            }
            let dirty_seq = self
                .notification_ready
                .load(Ordering::SeqCst)
                .then(|| self.persister.mark_notifications_dirty());
            let unread_map = inbox.unread_counts_by_session();
            (unread_map, dirty_seq)
        };
        let unread = self.compute_listable_unread_total_from_map(&unread_map);
        self.unread_notifications.store(unread, Ordering::SeqCst);
        self.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
        dirty_seq
    }

    pub(super) async fn flush_notifications_to(&self, target_seq: u64) -> Result<(), AppError> {
        if !self.notification_ready.load(Ordering::SeqCst) {
            return Ok(());
        }
        self.persister
            .flush_notifications_to(target_seq, self.notifications.clone(), self.store.clone())
            .await
    }

    pub(super) fn clear_session_notices_sync(
        &self,
        host_id: &str,
        session_id: &str,
    ) -> Result<(), AppError> {
        let unread_map = {
            let _write = self.persister.lock_notifications_write();
            let mut inbox = lock(&self.notifications);
            let mut next = inbox.clone();
            if !next.mark_session_read(host_id, session_id) {
                return Ok(());
            }
            if self.notification_ready.load(Ordering::SeqCst) {
                self.save_notifications_locked(&_write, &next)?;
            }
            let unread_map = next.unread_counts_by_session();
            *inbox = next;
            unread_map
        };
        let unread = self.compute_listable_unread_total_from_map(&unread_map);
        self.unread_notifications.store(unread, Ordering::SeqCst);
        self.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
        Ok(())
    }

    pub(super) fn prune_host_notices(&self, host_id: &str) -> Result<bool, AppError> {
        let unread_map = {
            let _write = self.persister.lock_notifications_write();
            let mut inbox = lock(&self.notifications);
            let mut next = inbox.clone();
            if !next.prune_host(host_id) {
                return Ok(false);
            }
            if self.notification_ready.load(Ordering::SeqCst) {
                self.save_notifications_locked(&_write, &next)?;
            }
            let unread_map = next.unread_counts_by_session();
            *inbox = next;
            unread_map
        };
        let unread = self.compute_listable_unread_total_from_map(&unread_map);
        self.unread_notifications.store(unread, Ordering::SeqCst);
        self.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
        Ok(true)
    }

    /// Track which conversation is actually visible on screen (U4).
    /// Setting `visible = true` auto-acks existing and arriving notices for that conversation.
    pub async fn set_viewing(
        self: &Arc<Self>,
        host_id: String,
        session_id: String,
        visible: bool,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            if host_id.len() > 128 || session_id.len() > 128 {
                return Err(AppError::State(
                    "invalid viewing conversation target".into(),
                ));
            }
            if visible {
                if host_id.is_empty() || session_id.is_empty() {
                    return Err(AppError::State(
                        "invalid viewing conversation target".into(),
                    ));
                }
                *lock(&core.viewing_conversation) = Some((host_id.clone(), session_id.clone()));
                core.clear_session_notices_sync(&host_id, &session_id)?;
            } else {
                let mut current = lock(&core.viewing_conversation);
                if host_id.is_empty()
                    || session_id.is_empty()
                    || current
                        .as_ref()
                        .is_some_and(|(h, s)| h == &host_id && s == &session_id)
                {
                    *current = None;
                }
            }
            Ok(())
        })
        .await
    }

    // A cached event or push can precede the first catalog containing its lineage.
    pub(super) fn prune_child_notices(&self) -> Result<(), AppError> {
        self.reconcile_notices()
    }

    fn require_user_notice(&self, host: &str, session: &str) -> Result<(), AppError> {
        if lock(&self.session_book).delegated_child(host, session) {
            return Err(AppError::State(
                "notification belongs to the parent session".into(),
            ));
        }
        Ok(())
    }

    pub fn notification_host(&self, id: &str) -> Result<String, AppError> {
        let (host, event) = id
            .split_once('/')
            .ok_or_else(|| AppError::State("invalid notification target".into()))?;
        if event.len() != 64 || !event.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(AppError::State("invalid notification identity".into()));
        }
        self.host(host)?;
        Ok(host.into())
    }
    pub async fn load_notification(self: &Arc<Self>, id: String) -> Result<AgentNotice, AppError> {
        let core = self.clone();
        dispatch(async move {
            let host = core.notification_host(&id)?;
            let label = core.host_label(&host);
            // Match by id regardless of `verified` so monotonic `read` state is never reverted (U5).
            let existing = core.notifications().into_iter().find(|item| item.id == id);
            if let Some(mut item) = existing.clone().filter(|item| item.verified) {
                if item.host_label.is_empty() {
                    item.host_label = label;
                }
                return Ok(item);
            }
            let connection = core.connection()?;
            if connection.host.id != host {
                return Err(AppError::State(
                    "notification target is not connected".into(),
                ));
            }
            let raw = id.split_once('/').map(|pair| pair.1).unwrap_or_default();
            let command = format!(
                "\"$HOME/.local/bin/kite-node\" notification-get {}",
                composer::quote(raw)
            );
            let output = connection.ssh.exec(&command, &[]).await?;
            if output.exit_status != Some(0) {
                return Err(AppError::State("notification could not be verified".into()));
            }
            let event: Option<kite_agent::notifications::Event> =
                serde_json::from_slice(&output.stdout)
                    .map_err(|_| AppError::State("invalid notification response".into()))?;
            let event = event
                .filter(|event| event.id == raw && event.valid())
                .ok_or_else(|| AppError::State("notification expired or unavailable".into()))?;
            core.require_user_notice(&host, &event.session_id)?;
            let auto_read = {
                let book = lock(&core.session_book);
                !book.is_active_listable(&host, &event.session_id)
                    || core.is_viewing(&host, &event.session_id)
            };
            let _write = core.persister.lock_notifications_write();
            let mut inbox = lock(&core.notifications);
            let prior_read = inbox
                .items
                .iter()
                .find(|old| old.id == id)
                .is_some_and(|old| old.read)
                || existing.is_some_and(|old| old.read);
            let item = AgentNotice {
                id,
                host_id: host,
                host_label: label,
                session_id: event.session_id,
                title: event.title,
                kind: event.kind,
                created_ms: event.created_ms,
                read: prior_read || auto_read,
                alerted: true,
                interaction: event.interaction,
                verified: true,
            };
            let mut next = inbox.clone();
            next.items.retain(|old| old.id != item.id);
            next.items.push(item.clone());
            next.items.sort_by_key(|entry| entry.created_ms);
            if next.items.len() > 200 {
                next.items.remove(0);
            }
            core.save_notifications_locked(&_write, &next)?;
            let unread_map = next.unread_counts_by_session();
            *inbox = next;
            drop(inbox);
            drop(_write);
            let unread = core.compute_listable_unread_total_from_map(&unread_map);
            core.unread_notifications.store(unread, Ordering::SeqCst);
            core.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
            Ok(item)
        })
        .await
    }
    pub async fn register_push(
        self: &Arc<Self>,
        device_id: String,
        token: Option<String>,
        project_id: String,
    ) -> Result<bool, AppError> {
        let core = self.clone();
        dispatch(async move {
            if device_id.is_empty()
                || device_id.len() > 128
                || !device_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
                || project_id.len() > 63
                || token.as_ref().is_some_and(|t| t.len() > 4096)
            {
                return Err(AppError::State("invalid push registration".into()));
            }
            let connection = core.connection()?;
            let mut bytes = serde_json::to_vec(&serde_json::json!({
                "device_id": device_id,
                "host_id": connection.host.id,
                "token": token,
                "project_id": project_id
            }))
            .map_err(|e| AppError::State(e.to_string()))?;
            bytes.push(b'\n');
            let output = connection
                .ssh
                .exec("\"$HOME/.local/bin/kite-node\" push-register", &bytes)
                .await?;
            if output.exit_status != Some(0) {
                return Err(AppError::State(
                    "host push registration unavailable; check matching host version".into(),
                ));
            }
            let status: serde_json::Value = serde_json::from_slice(&output.stdout)
                .map_err(|_| AppError::State("invalid push registration response".into()))?;
            Ok(status["configured"] == true)
        })
        .await
    }

    pub async fn register_push_channel(
        self: &Arc<Self>,
        request: PushRegistrationRequest,
    ) -> Result<PushRegistrationStatus, AppError> {
        let core = self.clone();
        dispatch(async move {
            let connection = core.connection()?;
            let bytes = build_push_register_payload(&connection.host.id, &request)?;
            let output = connection
                .ssh
                .exec("\"$HOME/.local/bin/kite-node\" push-register", &bytes)
                .await?;
            if output.exit_status != Some(0) {
                return Err(AppError::State(
                    "host push registration unavailable; check matching host version".into(),
                ));
            }
            let status: serde_json::Value = serde_json::from_slice(&output.stdout)
                .map_err(|_| AppError::State("invalid push registration response".into()))?;
            let channel = status
                .get("channel")
                .and_then(|v| serde_json::from_value::<PushChannel>(v.clone()).ok())
                .unwrap_or(request.channel);
            let privacy_mode = status
                .get("privacy_mode")
                .and_then(|v| serde_json::from_value::<PushPrivacyMode>(v.clone()).ok())
                .unwrap_or(request.privacy_mode);
            Ok(PushRegistrationStatus {
                configured: status["configured"] == true,
                registered: status["registered"] == true,
                channel,
                privacy_mode,
            })
        })
        .await
    }

    /// A system push is a wake-up hint. Its session is resolved over pinned SSH on tap.
    pub async fn receive_push(
        self: &Arc<Self>,
        id: String,
        kind: Kind,
        session_id: String,
        created_ms: i64,
    ) -> Result<AgentNotice, AppError> {
        self.receive_push_with_title(id, kind, session_id, created_ms, None)
            .await
    }

    /// Parse a self-hosted (`ntfy` / `unifiedpush`) outbound wake-up payload JSON and record it.
    pub async fn receive_push_payload(
        self: &Arc<Self>,
        payload_json: String,
    ) -> Result<AgentNotice, AppError> {
        if payload_json.len() > MAX_PUSH_REQUEST_BYTES {
            return Err(AppError::State("push payload too large".into()));
        }
        let payload: OutboundPushPayload = serde_json::from_str(&payload_json)
            .map_err(|_| AppError::State("invalid push payload".into()))?;
        if payload.version != 1 {
            return Err(AppError::State("unsupported push payload version".into()));
        }
        let host = self.notification_host(&payload.kite_notice_id)?;
        if host != payload.host_id {
            return Err(AppError::State("push payload host mismatch".into()));
        }
        let title = payload
            .session_title
            .map(|t| {
                t.chars()
                    .map(|c| if c.is_control() { ' ' } else { c })
                    .collect::<String>()
            })
            .map(|t| t.trim().chars().take(160).collect::<String>())
            .filter(|t| !t.is_empty());
        self.receive_push_with_title(
            payload.kite_notice_id,
            payload.kind,
            payload.session_id,
            payload.created_ms,
            title,
        )
        .await
    }

    async fn receive_push_with_title(
        self: &Arc<Self>,
        id: String,
        kind: Kind,
        session_id: String,
        created_ms: i64,
        hint_title: Option<String>,
    ) -> Result<AgentNotice, AppError> {
        let core = self.clone();
        dispatch(async move {
            let host = core.notification_host(&id)?;
            if session_id.is_empty()
                || session_id.len() > 128
                || session_id.chars().any(char::is_control)
                || created_ms < 0
            {
                return Err(AppError::State("invalid push event metadata".into()));
            }
            core.require_user_notice(&host, &session_id)?;
            let auto_read = {
                let book = lock(&core.session_book);
                !book.is_active_listable(&host, &session_id) || core.is_viewing(&host, &session_id)
            };
            let label = core.host_label(&host);
            let _write = core.persister.lock_notifications_write();
            let mut inbox = lock(&core.notifications);
            if let Some(mut item) = inbox.items.iter().find(|item| item.id == id).cloned() {
                if item.host_label.is_empty() {
                    item.host_label = label;
                }
                return Ok(item);
            }
            let mut next = inbox.clone();
            let item = AgentNotice {
                id,
                host_id: host,
                host_label: label,
                session_id,
                title: hint_title.unwrap_or_else(|| "Kite".into()),
                kind,
                created_ms,
                read: auto_read,
                alerted: auto_read,
                interaction: None,
                verified: false,
            };
            next.items.push(item.clone());
            next.items.sort_by_key(|item| item.created_ms);
            if next.items.len() > 200 {
                next.items.remove(0);
            }
            core.save_notifications_locked(&_write, &next)?;
            let unread_map = next.unread_counts_by_session();
            *inbox = next;
            drop(inbox);
            drop(_write);
            let unread = core.compute_listable_unread_total_from_map(&unread_map);
            core.unread_notifications.store(unread, Ordering::SeqCst);
            core.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
            Ok(item)
        })
        .await
    }
    pub fn notifications(&self) -> Vec<AgentNotice> {
        let machines = lock(&self.session_book).machines.clone();
        let hosts = lock(&self.store)
            .as_ref()
            .map(|s| s.data().hosts.clone())
            .unwrap_or_default();
        lock(&self.notifications)
            .items
            .iter()
            .rev()
            .cloned()
            .map(|mut item| {
                item.host_label = resolve_host_label(&item.host_id, &[], &hosts, &machines);
                item
            })
            .collect()
    }
    // Apply one delivery plan atomically. A burst of old events must not write
    // the whole inbox and publish a multi-host snapshot once per notice.
    async fn edit_notices(
        self: &Arc<Self>,
        edit: impl FnOnce(&mut [AgentNotice]) -> Result<bool, AppError> + Send + 'static,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let unread_map = {
                let _write = core.persister.lock_notifications_write();
                let mut inbox = lock(&core.notifications);
                let mut next = inbox.clone();
                if !edit(&mut next.items)? {
                    return Ok(());
                }
                core.save_notifications_locked(&_write, &next)?;
                let unread_map = next.unread_counts_by_session();
                *inbox = next;
                unread_map
            };
            let unread = core.compute_listable_unread_total_from_map(&unread_map);
            core.unread_notifications.store(unread, Ordering::SeqCst);
            core.update(|s| s.notification_revision = s.notification_revision.wrapping_add(1));
            Ok(())
        })
        .await
    }

    pub async fn acknowledge_notification(
        self: &Arc<Self>,
        id: String,
        read: bool,
        alerted: bool,
    ) -> Result<(), AppError> {
        self.edit_notices(move |items| {
            let item = items
                .iter_mut()
                .find(|item| item.id == id)
                .ok_or_else(|| AppError::State("notification unavailable".into()))?;
            Ok(item.acknowledge(read, alerted))
        })
        .await
    }

    pub(super) async fn acknowledge_notifications(
        self: &Arc<Self>,
        read_ids: Vec<String>,
        alerted_ids: Vec<String>,
    ) -> Result<(), AppError> {
        if read_ids.len() + alerted_ids.len() > 200 {
            return Err(AppError::State("notification batch too large".into()));
        }
        // Only mutate ids observed by this plan. New arrivals and evicted
        // notices can race OS delivery, and read/alerted flags are monotonic.
        let read: BTreeSet<_> = read_ids.into_iter().collect();
        let alerted: BTreeSet<_> = alerted_ids.into_iter().collect();
        self.edit_notices(move |items| {
            let mut changed = false;
            for item in items {
                let reading = read.contains(&item.id);
                changed |= item.acknowledge(reading, reading || alerted.contains(&item.id));
            }
            Ok(changed)
        })
        .await
    }

    pub async fn mark_all_notifications_read(self: &Arc<Self>) -> Result<(), AppError> {
        self.edit_notices(|items| {
            let mut changed = false;
            for item in items {
                changed |= item.acknowledge(true, true);
            }
            Ok(changed)
        })
        .await
    }

    pub async fn mark_session_notifications_read(
        self: &Arc<Self>,
        host_id: String,
        session_id: String,
    ) -> Result<(), AppError> {
        if host_id.is_empty()
            || host_id.len() > 128
            || session_id.is_empty()
            || session_id.len() > 128
        {
            return Err(AppError::State(
                "invalid notification session target".into(),
            ));
        }
        self.edit_notices(move |items| {
            let mut changed = false;
            for item in items {
                if item.host_id == host_id && item.session_id == session_id {
                    changed |= item.acknowledge(true, true);
                }
            }
            Ok(changed)
        })
        .await
    }
    fn save_notifications_locked(
        &self,
        write_guard: &std::sync::MutexGuard<'_, ()>,
        inbox: &NotificationInbox,
    ) -> Result<(), AppError> {
        if !self.notification_ready.load(Ordering::SeqCst) {
            return Err(AppError::State(
                "notification storage unavailable; existing file preserved".into(),
            ));
        }
        self.persister
            .persist_notifications_locked(write_guard, inbox, &self.store)
    }
    pub(super) fn start_notification_sync(
        self: &Arc<Self>,
        connection: Arc<Connected>,
        generation: u64,
    ) {
        if let Some(job) = lock(&self.notification_job).take() {
            job.abort();
        }
        if !self.notification_ready.load(Ordering::SeqCst) {
            return;
        }
        let core = self.clone();
        *lock(&self.notification_job) = Some(tokio::spawn(async move {
            let retry_minimum = Duration::from_secs(1);
            let mut retry = retry_minimum;
            core.notification_sync_wake.notified().await;
            loop {
                if core.generation.load(Ordering::SeqCst) != generation
                    || connection.ssh.is_closed()
                {
                    return;
                }
                let after = lock(&core.notifications)
                    .cursors
                    .get(&connection.host.id)
                    .cloned();
                let command = format!(
                    "\"$HOME/.local/bin/kite-node\" notifications{}",
                    after
                        .as_ref()
                        .map(|after| format!(" --after {}", composer::quote(after)))
                        .unwrap_or_default()
                );
                let mut more = false;
                let result = async {
                    let output = connection.ssh.exec(&command, &[]).await?;
                    if output.exit_status != Some(0) {
                        return Err(AppError::State(
                            "host notification service unavailable; check the matching host version"
                                .into(),
                        ));
                    }
                    let mut page: Page = serde_json::from_slice(&output.stdout)
                        .map_err(|_| AppError::State("invalid notification page".into()))?;
                    if !page.valid() {
                        return Err(AppError::State(
                            "invalid notification page identity, ordering or limits".into(),
                        ));
                    }
                    let has_next_page = page.more && after.as_deref() != Some(&page.cursor);
                    if core.generation.load(Ordering::SeqCst) != generation {
                        return Ok(Vec::new());
                    }
                    if page.events.is_empty() && after.as_deref() == Some(&page.cursor) {
                        return Ok(Vec::new());
                    }
                    // Older hosts may replay child notices. Advance the cursor
                    // even if this page contains no user-facing events.
                    // Ingest unknown/archived/child sessions (when catalog is known) and
                    // the currently visible conversation as read=true, alerted=true (U1/U4).
                    let label = core.host_label(&connection.host.id);
                    let viewing = lock(&core.viewing_conversation).clone();
                    let listable_ids = {
                        let book = lock(&core.session_book);
                        let listable_ids: BTreeSet<String> = book
                            .catalogs
                            .get(&connection.host.id)
                            .into_iter()
                            .flatten()
                            .filter(|r| !r.archived && !r.is_delegated_child())
                            .map(|r| r.id.clone())
                            .collect();
                        page.events
                            .retain(|e| !book.delegated_child(&connection.host.id, &e.session_id));
                        listable_ids
                    };
                    let _write = core.persister.lock_notifications_write();
                    let mut inbox = lock(&core.notifications);
                    let mut next = inbox.clone();
                    let mut fresh = Vec::new();
                    if next.ingest_with_policy(
                        &connection.host.id,
                        &label,
                        page,
                        |sid| listable_ids.contains(sid),
                        |sid| {
                            viewing
                                .as_ref()
                                .is_some_and(|(h, s)| h == &connection.host.id && s == sid)
                        },
                    ) {
                        fresh = next
                            .items
                            .iter()
                            .filter(|item| !inbox.items.iter().any(|old| old.id == item.id))
                            .map(AgentNotice::conversation)
                            .collect();
                        core.save_notifications_locked(&_write, &next)?;
                        more = has_next_page;
                        let unread_map = next.unread_counts_by_session();
                        *inbox = next;
                        drop(inbox);
                        drop(_write);
                        let unread = core.compute_listable_unread_total_from_map(&unread_map);
                        core.unread_notifications.store(unread, Ordering::SeqCst);
                        core.update(|s| {
                            s.notification_revision = s.notification_revision.wrapping_add(1)
                        });
                    }
                    Ok::<_, AppError>(fresh)
                }
                .await;
                let failed = result.is_err();
                let (fresh, problem) = match result {
                    Ok(fresh) => (fresh, None),
                    Err(error) => (
                        Vec::new(),
                        Some(error.to_string().chars().take(256).collect::<String>()),
                    ),
                };
                for key in &fresh {
                    core.route_notice(&connection, key).await;
                }
                if core.generation.load(Ordering::SeqCst) == generation
                    && lock(&core.state).snapshot.notification_problem != problem
                {
                    core.update(|s| s.notification_problem = problem);
                }
                if failed {
                    tokio::time::sleep(retry).await;
                    retry = (retry * 2).min(Duration::from_secs(30));
                } else if !more {
                    retry = retry_minimum;
                    core.notification_sync_wake.notified().await;
                } else {
                    retry = retry_minimum;
                }
            }
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kite_agent::notifications::Event;
    #[test]
    fn reconnect_pages_do_not_duplicate_or_mark_notifications_read() {
        let mut inbox = NotificationInbox::default();
        let event = Event {
            id: "a".repeat(64),
            sequence: 1,
            created_ms: 10,
            session_id: "session".into(),
            title: "project".into(),
            kind: Kind::Completed,
            source: "source".into(),
            interaction: None,
        };
        let page = Page {
            node_id: "node".into(),
            cursor: "node:1".into(),
            reset: false,
            more: false,
            events: vec![event],
        };
        assert!(inbox.ingest("host", "wen-h255", page.clone()));
        assert!(!inbox.ingest("host", "wen-h255", page));
        assert_eq!(inbox.items.len(), 1);
        assert_eq!(inbox.items[0].host_label, "wen-h255");
        assert_eq!(inbox.unread_count(), 1);
        assert!(!inbox.items[0].read);
        assert!(!inbox.items[0].alerted);
        let recovered: NotificationInbox =
            serde_json::from_slice(&serde_json::to_vec(&inbox).unwrap()).unwrap();
        assert!(recovered.valid());
        assert_eq!(recovered.cursors["host"], "node:1");
    }

    #[test]
    fn push_endpoint_validation_enforces_https_or_loopback_tailscale_and_ntfy_topic() {
        // Allowed
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh/kite-alerts").is_ok());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://127.0.0.1:8080/kite").is_ok());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://localhost:8080/kite").is_ok());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://[::1]:8080/kite").is_ok());
        assert!(
            validate_push_endpoint(PushChannel::Ntfy, "http://100.68.139.34:8080/kite").is_ok()
        );
        assert!(
            validate_push_endpoint(PushChannel::Ntfy, "http://wen-h255.tail1234.ts.net/kite")
                .is_ok()
        );
        assert!(
            validate_push_endpoint(
                PushChannel::UnifiedPush,
                "http://[fd7a:115c:a1e0::1]:8080/up"
            )
            .is_ok()
        );
        assert!(validate_push_endpoint(PushChannel::UnifiedPush, "https://up.example.com").is_ok());

        // Rejected
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh/").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh/?poll=1").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://example.com/topic").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://192.168.1.5/topic").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://100.63.0.1/topic").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "http://100.128.0.1/topic").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://user:pass@ntfy.sh/t").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh/topic#frag").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "https://ntfy.sh/to pic").is_err());
        assert!(validate_push_endpoint(PushChannel::Ntfy, "ftp://ntfy.sh/topic").is_err());
    }

    #[test]
    fn push_register_wire_payload_matches_host_contract() {
        let req = PushRegistrationRequest {
            device_id: "phone-1".into(),
            channel: PushChannel::UnifiedPush,
            token: None,
            project_id: String::new(),
            endpoint: Some("https://up.example.com/hook".into()),
            privacy_mode: PushPrivacyMode::Generic,
        };
        let bytes = build_push_register_payload("host-1", &req).unwrap();
        assert!(bytes.ends_with(b"\n"));
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["device_id"], "phone-1");
        assert_eq!(value["host_id"], "host-1");
        assert_eq!(value["channel"], "unifiedpush");
        assert_eq!(value["endpoint"], "https://up.example.com/hook");
        assert_eq!(value["privacy_mode"], "generic");
        assert!(value.get("token").is_none());

        let revoke = PushRegistrationRequest {
            device_id: "phone-1".into(),
            channel: PushChannel::Ntfy,
            token: None,
            project_id: String::new(),
            endpoint: None,
            privacy_mode: PushPrivacyMode::Labels,
        };
        let bytes = build_push_register_payload("host-1", &revoke).unwrap();
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["channel"], "ntfy");
        assert!(value["endpoint"].is_null());
        assert_eq!(value["privacy_mode"], "labels");
    }

    #[tokio::test]
    async fn cold_unifiedpush_payload_persists_without_ssh_and_survives_restart() {
        struct MemSecrets(Mutex<BTreeMap<String, Vec<u8>>>);
        impl SecretStorage for MemSecrets {
            fn read(&self, name: &str) -> Result<Option<Vec<u8>>, String> {
                Ok(lock(&self.0).get(name).cloned())
            }
            fn write(&self, name: &str, value: &[u8]) -> Result<(), String> {
                lock(&self.0).insert(name.into(), value.to_vec());
                Ok(())
            }
        }
        struct Silent;
        impl Observer for Silent {
            fn changed(&self, _: Snapshot) {}
        }

        let dir = std::env::temp_dir().join(format!("kite-cold-up-{}", new_device_id().unwrap()));
        let secrets = Arc::new(MemSecrets(Mutex::new(BTreeMap::new())));

        // Step 1: persist a saved host, then drop the client so the next instance starts cold.
        {
            let client = ClientCore::new(secrets.clone(), Arc::new(Silent));
            client
                .initialize(
                    dir.clone(),
                    "phone".into(),
                    LegacyImport {
                        source: "test".into(),
                        host: None,
                        trusted_keys: vec![],
                    },
                )
                .await
                .unwrap();
            client
                .save_host(Host {
                    id: "host-a".into(),
                    host: "wen-h255.ts.net".into(),
                    port: 22,
                    username: "user".into(),
                    terminal_path: None,
                    stream_host: None,
                    sunshine_port: 47989,
                })
                .await
                .unwrap();
        }

        // Step 2: cold start with zero SSH connections (simulating background UnifiedPush wake-up).
        let notice_id = format!("host-a/{}", "b".repeat(64));
        {
            let cold = ClientCore::new(secrets.clone(), Arc::new(Silent));
            cold.initialize(
                dir.clone(),
                "phone".into(),
                LegacyImport {
                    source: "test".into(),
                    host: None,
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();
            let before = cold.snapshot();
            assert_eq!(before.unread_total, 0);
            assert!(
                before
                    .host_connections
                    .iter()
                    .all(|ws| ws.connection == ConnectionPhase::Disconnected)
            );

            // Unknown host is rejected before writing anything.
            let unknown_payload = serde_json::json!({
                "version": 1,
                "kite_notice_id": format!("unknown-host/{}", "c".repeat(64)),
                "host_id": "unknown-host",
                "session_id": "sess-1",
                "kind": "attention",
                "created_ms": 100
            })
            .to_string();
            assert!(cold.receive_push_payload(unknown_payload).await.is_err());

            // Control characters in session_id are rejected.
            let bad_session_payload = serde_json::json!({
                "version": 1,
                "kite_notice_id": format!("host-a/{}", "d".repeat(64)),
                "host_id": "host-a",
                "session_id": "sess\n1",
                "kind": "attention",
                "created_ms": 100
            })
            .to_string();
            assert!(
                cold.receive_push_payload(bad_session_payload)
                    .await
                    .is_err()
            );

            // Valid cold UnifiedPush payload succeeds before catalog arrives:
            // stays unread in notifications.json, excluded by U1 until catalog arrives.
            let valid_payload = serde_json::json!({
                "version": 1,
                "kite_notice_id": notice_id,
                "host_id": "host-a",
                "session_id": "sess-cold",
                "kind": "question",
                "created_ms": 1733640000100i64,
                "session_title": "Review\tPR #55"
            })
            .to_string();
            let notice = cold
                .receive_push_payload(valid_payload.clone())
                .await
                .unwrap();
            assert_eq!(notice.id, notice_id);
            assert_eq!(notice.host_id, "host-a");
            assert_eq!(notice.host_label, "wen-h255.ts.net");
            assert_eq!(notice.session_id, "sess-cold");
            assert_eq!(notice.title, "Review PR #55");
            // Outside listable domain L (catalog not yet cached): persisted read & alerted (B-9).
            assert!(notice.read);
            assert!(notice.alerted);
            assert!(!notice.verified);

            let after = cold.snapshot();
            assert_eq!(after.unread_total, 0);
            assert!(after.notification_revision > before.notification_revision);
            assert_eq!(cold.notifications().len(), 1);
            assert!(cold.notifications()[0].read);

            // Re-delivering the same payload is idempotent.
            let dup = cold.receive_push_payload(valid_payload).await.unwrap();
            assert_eq!(dup.id, notice_id);
            assert_eq!(dup.host_label, "wen-h255.ts.net");
            assert_eq!(cold.snapshot().unread_total, 0);
            assert_eq!(cold.notifications().len(), 1);
        }

        // Step 3: fresh process restart reads the persisted out-of-domain notice as read.
        {
            let restarted = ClientCore::new(secrets, Arc::new(Silent));
            restarted
                .initialize(
                    dir.clone(),
                    "phone".into(),
                    LegacyImport {
                        source: "test".into(),
                        host: None,
                        trusted_keys: vec![],
                    },
                )
                .await
                .unwrap();
            assert_eq!(restarted.snapshot().unread_total, 0);
            let items = restarted.notifications();
            assert_eq!(items.len(), 1);
            assert_eq!(items[0].id, notice_id);
            assert!(items[0].read);
            assert!(items[0].alerted);
            assert_eq!(items[0].host_label, "wen-h255.ts.net");
            assert_eq!(items[0].session_id, "sess-cold");
        }

        let _ = std::fs::remove_dir_all(dir);
    }
}
