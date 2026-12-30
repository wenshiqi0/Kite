//! Private push subscriptions/outbox. Transport failure never interrupts chat or scanning.
use super::*;
use std::{
    fs::OpenOptions,
    io::Write,
    net::{Ipv4Addr, Ipv6Addr},
    sync::Mutex,
};

const MAX_ENDPOINT_LENGTH: usize = 2048;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum PushChannel {
    #[default]
    Fcm,
    Ntfy,
    Unifiedpush,
}

impl PushChannel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Fcm => "fcm",
            Self::Ntfy => "ntfy",
            Self::Unifiedpush => "unifiedpush",
        }
    }
    fn parse(raw: &str) -> Option<Self> {
        match raw {
            "fcm" => Some(Self::Fcm),
            "ntfy" => Some(Self::Ntfy),
            "unifiedpush" => Some(Self::Unifiedpush),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum PrivacyMode {
    #[default]
    Generic,
    Labels,
}

impl PrivacyMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Generic => "generic",
            Self::Labels => "labels",
        }
    }
    fn parse(raw: &str) -> Option<Self> {
        match raw {
            "generic" => Some(Self::Generic),
            "labels" => Some(Self::Labels),
            _ => None,
        }
    }
}

#[derive(Clone, Debug)]
pub(super) struct HostPushConfig {
    pub path: PathBuf,
    pub file_present: bool,
    pub allow_self_hosted: bool,
    pub privacy_mode: PrivacyMode,
    pub host_label: Option<String>,
    pub bearer_token_configured: bool,
    pub problem: Option<String>,
}

#[derive(Deserialize)]
struct RawHostPushConfig {
    #[serde(default = "default_push_config_version")]
    version: u32,
    #[serde(default = "default_true")]
    allow_self_hosted: bool,
    #[serde(default)]
    privacy_mode: PrivacyMode,
    #[serde(default)]
    host_label: Option<String>,
    #[serde(default)]
    bearer_token: Option<String>,
}

fn default_push_config_version() -> u32 {
    1
}

fn default_true() -> bool {
    true
}

impl HostPushConfig {
    pub fn path_for(config: &Config) -> PathBuf {
        config
            .source_path
            .as_ref()
            .and_then(|path| path.parent())
            .or_else(|| config.socket.parent())
            .unwrap_or_else(|| Path::new("."))
            .join("push.json")
    }

    pub fn load(config: &Config) -> Self {
        let path = Self::path_for(config);
        let fail_closed = |problem: &str| Self {
            path: path.clone(),
            file_present: true,
            allow_self_hosted: false,
            privacy_mode: PrivacyMode::Generic,
            host_label: None,
            bearer_token_configured: false,
            problem: Some(problem.into()),
        };
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) => meta,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Self {
                    path,
                    file_present: false,
                    allow_self_hosted: true,
                    privacy_mode: PrivacyMode::Generic,
                    host_label: None,
                    bearer_token_configured: false,
                    problem: None,
                };
            }
            Err(_) => return fail_closed("push configuration unreadable"),
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_file() {
            return fail_closed("push configuration must be a private regular file");
        }
        if meta.permissions().mode() & 0o077 != 0 {
            return fail_closed("push configuration must have 0600 permissions");
        }
        if meta.len() > 64 * 1024 {
            return fail_closed("push configuration exceeds size limit");
        }
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(_) => return fail_closed("push configuration unreadable"),
        };
        let raw: RawHostPushConfig = match serde_json::from_slice(&bytes) {
            Ok(raw) => raw,
            Err(_) => return fail_closed("invalid push configuration JSON"),
        };
        if raw.version != 1 {
            return fail_closed("unsupported push configuration version");
        }
        if raw
            .host_label
            .as_ref()
            .is_some_and(|label| label.chars().count() > 64 || label.chars().any(char::is_control))
        {
            return fail_closed("invalid push host label");
        }
        let bearer_token_configured = match raw.bearer_token.as_deref() {
            None | Some("") => false,
            Some(token) => {
                if token.len() > 4096 || token.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
                    return fail_closed("invalid push bearer token");
                }
                true
            }
        };
        Self {
            path,
            file_present: true,
            allow_self_hosted: raw.allow_self_hosted,
            privacy_mode: raw.privacy_mode,
            host_label: raw
                .host_label
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty()),
            bearer_token_configured,
            problem: None,
        }
    }

    pub fn effective_privacy(&self, requested: Option<PrivacyMode>) -> PrivacyMode {
        match (self.privacy_mode, requested) {
            (PrivacyMode::Labels, None | Some(PrivacyMode::Labels)) => PrivacyMode::Labels,
            _ => PrivacyMode::Generic,
        }
    }
}

pub(super) fn is_loopback_or_tailscale_host(host: &str) -> bool {
    if host.is_empty() {
        return false;
    }
    if let Some(ipv6_raw) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        let Ok(ip) = ipv6_raw.parse::<Ipv6Addr>() else {
            return false;
        };
        let seg = ip.segments();
        return ip.is_loopback() || (seg[0] == 0xfd7a && seg[1] == 0x115c && seg[2] == 0xa1e0);
    }
    let lower = host.to_ascii_lowercase();
    if lower == "localhost" {
        return true;
    }
    if let Ok(ip) = lower.parse::<Ipv4Addr>() {
        let octets = ip.octets();
        return ip.is_loopback() || (octets[0] == 100 && (octets[1] & 0xc0) == 64);
    }
    lower.ends_with(".ts.net")
        && lower.len() > ".ts.net".len()
        && !lower.starts_with('.')
        && !lower.contains("..")
        && lower
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
}

pub(super) fn validate_push_endpoint(endpoint: &str, channel: PushChannel) -> Result<()> {
    if endpoint.is_empty()
        || endpoint.len() > MAX_ENDPOINT_LENGTH
        || endpoint.bytes().any(|b| b <= 32 || b == 127)
        || endpoint.contains('#')
        || endpoint.contains('\\')
    {
        return Err(Error::Protocol("invalid push endpoint"));
    }
    let (scheme, rest) = endpoint
        .split_once("://")
        .ok_or(Error::Protocol("invalid push endpoint"))?;
    let is_https = if scheme.eq_ignore_ascii_case("https") {
        true
    } else if scheme.eq_ignore_ascii_case("http") {
        false
    } else {
        return Err(Error::Protocol(
            "push endpoint must use https or loopback/tailscale http",
        ));
    };
    let authority_end = rest.find(['/', '?']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    let path_and_query = &rest[authority_end..];
    if authority.is_empty() || authority.contains('@') {
        return Err(Error::Protocol("invalid push endpoint authority"));
    }
    let host = if authority.starts_with('[') {
        let close = authority
            .find(']')
            .ok_or(Error::Protocol("invalid push endpoint host"))?;
        let ipv6_inner = &authority[1..close];
        if ipv6_inner.parse::<Ipv6Addr>().is_err() {
            return Err(Error::Protocol("invalid push endpoint IPv6 host"));
        }
        let suffix = &authority[close + 1..];
        if !suffix.is_empty() {
            let port_str = suffix
                .strip_prefix(':')
                .ok_or(Error::Protocol("invalid push endpoint port"))?;
            let port: u16 = port_str
                .parse()
                .map_err(|_| Error::Protocol("invalid push endpoint port"))?;
            if port == 0 || !port_str.bytes().all(|b| b.is_ascii_digit()) {
                return Err(Error::Protocol("invalid push endpoint port"));
            }
        }
        &authority[..=close]
    } else {
        let (host, port) = match authority.split_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (authority, None),
        };
        if host.is_empty()
            || host.starts_with('.')
            || host.ends_with('.')
            || host.starts_with('-')
            || host.ends_with('-')
            || host.contains("..")
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
        {
            return Err(Error::Protocol("invalid push endpoint host"));
        }
        if let Some(port_str) = port {
            let port: u16 = port_str
                .parse()
                .map_err(|_| Error::Protocol("invalid push endpoint port"))?;
            if port == 0 || !port_str.bytes().all(|b| b.is_ascii_digit()) {
                return Err(Error::Protocol("invalid push endpoint port"));
            }
        }
        host
    };
    if !is_https && !is_loopback_or_tailscale_host(host) {
        return Err(Error::Protocol(
            "push endpoint must use https or loopback/tailscale http",
        ));
    }
    if channel == PushChannel::Ntfy {
        let path = path_and_query
            .split_once('?')
            .map_or(path_and_query, |(p, _)| p);
        if !path.split('/').any(|seg| !seg.is_empty()) {
            return Err(Error::Protocol("ntfy endpoint requires a topic path"));
        }
    }
    Ok(())
}

#[derive(Clone, Deserialize, Serialize)]
struct Device {
    #[serde(default)]
    channel: PushChannel,
    host_id: String,
    #[serde(default)]
    token: String,
    #[serde(default)]
    project_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    endpoint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    privacy_mode: Option<PrivacyMode>,
    after: String,
    updated_ms: i64,
    retry_at: i64,
    failures: u32,
}
#[derive(Clone, Deserialize, Serialize)]
struct State {
    version: u32,
    devices: BTreeMap<String, Device>,
}
pub(super) struct Push {
    state: Mutex<State>,
    path: PathBuf,
}
impl Push {
    pub fn open(directory: &Path) -> Result<Self> {
        let path = directory.join("push-devices.json");
        let state = match fs::read(&path) {
            Ok(bytes) if bytes.len() <= 256 * 1024 => {
                let state: State = serde_json::from_slice(&bytes)?;
                if state.version != 1 || state.devices.len() > 32 {
                    return Err(Error::Config("invalid push registry"));
                }
                state
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => State {
                version: 1,
                devices: BTreeMap::new(),
            },
            _ => return Err(Error::Config("push registry unavailable or too large")),
        };
        Ok(Self {
            state: Mutex::new(state),
            path,
        })
    }
    fn save(&self, next: &State) -> Result<()> {
        let bytes = serde_json::to_vec(next)?;
        let path = self.path.with_extension("pending");
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&path)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        fs::rename(path, &self.path)?;
        if let Some(parent) = self.path.parent() {
            fs::File::open(parent)?.sync_all()?
        }
        Ok(())
    }
    pub fn register(
        &self,
        params: &Value,
        cursor: String,
        fcm_configured: bool,
        host_push: &HostPushConfig,
    ) -> Result<Value> {
        let id = params["device_id"].as_str().unwrap_or_default();
        let host = params["host_id"].as_str().unwrap_or_default();
        let valid = |s: &str, max: usize| {
            !s.is_empty()
                && s.len() <= max
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        };
        if !valid(id, 128) || !valid(host, 128) {
            return Err(Error::Protocol("invalid push device/host identity"));
        }
        let explicit_channel = match params.get("channel") {
            None | Some(Value::Null) => None,
            Some(Value::String(raw)) => {
                Some(PushChannel::parse(raw).ok_or(Error::Protocol("unsupported push channel"))?)
            }
            _ => return Err(Error::Protocol("unsupported push channel")),
        };
        let channel = explicit_channel.unwrap_or(PushChannel::Fcm);
        let requested_privacy = match params.get("privacy_mode") {
            None | Some(Value::Null) => None,
            Some(Value::String(raw)) => {
                Some(PrivacyMode::parse(raw).ok_or(Error::Protocol("invalid push privacy mode"))?)
            }
            _ => return Err(Error::Protocol("invalid push privacy mode")),
        };
        let effective_privacy = host_push.effective_privacy(requested_privacy);
        let configured = match channel {
            PushChannel::Fcm => fcm_configured,
            PushChannel::Ntfy | PushChannel::Unifiedpush => host_push.allow_self_hosted,
        };
        let mut guard = self
            .state
            .lock()
            .map_err(|_| Error::Protocol("push registry locked"))?;
        let mut next = guard.clone();
        let key = format!("{id}/{host}");
        let registered = match channel {
            PushChannel::Fcm => {
                if let Some(token) = params["token"].as_str() {
                    let project = params["project_id"].as_str().unwrap_or_default();
                    if token.len() < 8
                        || token.len() > 4096
                        || token.bytes().any(|b| b <= 32)
                        || !valid(project, 63)
                    {
                        return Err(Error::Protocol("invalid push registration"));
                    }
                    if !next.devices.contains_key(&key) && next.devices.len() >= 32 {
                        return Err(Error::Config("push device capacity exceeded"));
                    }
                    let after = next
                        .devices
                        .get(&key)
                        .map(|d| d.after.clone())
                        .unwrap_or(cursor);
                    next.devices.insert(
                        key,
                        Device {
                            channel: PushChannel::Fcm,
                            host_id: host.into(),
                            token: token.into(),
                            project_id: project.into(),
                            endpoint: None,
                            privacy_mode: requested_privacy,
                            after,
                            updated_ms: now(),
                            retry_at: 0,
                            failures: 0,
                        },
                    );
                    true
                } else if params["token"].is_null() {
                    let should_remove = match explicit_channel {
                        None => true,
                        Some(expected) => next
                            .devices
                            .get(&key)
                            .is_some_and(|d| d.channel == expected),
                    };
                    if should_remove {
                        next.devices.remove(&key);
                    }
                    false
                } else {
                    return Err(Error::Protocol("invalid push registration"));
                }
            }
            PushChannel::Ntfy | PushChannel::Unifiedpush => {
                if let Some(endpoint) = params["endpoint"].as_str() {
                    validate_push_endpoint(endpoint, channel)?;
                    if !next.devices.contains_key(&key) && next.devices.len() >= 32 {
                        return Err(Error::Config("push device capacity exceeded"));
                    }
                    let after = next
                        .devices
                        .get(&key)
                        .map(|d| d.after.clone())
                        .unwrap_or(cursor);
                    next.devices.insert(
                        key,
                        Device {
                            channel,
                            host_id: host.into(),
                            token: String::new(),
                            project_id: String::new(),
                            endpoint: Some(endpoint.into()),
                            privacy_mode: requested_privacy,
                            after,
                            updated_ms: now(),
                            retry_at: 0,
                            failures: 0,
                        },
                    );
                    true
                } else if params["endpoint"].is_null() && params["token"].is_null() {
                    if next.devices.get(&key).is_some_and(|d| d.channel == channel) {
                        next.devices.remove(&key);
                    }
                    false
                } else {
                    return Err(Error::Protocol("invalid push registration"));
                }
            }
        };
        self.save(&next)?;
        *guard = next;
        Ok(json!({
            "configured": configured,
            "registered": registered,
            "channel": channel.as_str(),
            "privacy_mode": effective_privacy.as_str(),
        }))
    }
    pub fn status(&self, fcm_configured: bool, host_push: &HostPushConfig) -> Value {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut fcm = 0usize;
        let mut ntfy = 0usize;
        let mut unifiedpush = 0usize;
        let mut retrying = 0usize;
        for device in state.devices.values() {
            match device.channel {
                PushChannel::Fcm => fcm += 1,
                PushChannel::Ntfy => ntfy += 1,
                PushChannel::Unifiedpush => unifiedpush += 1,
            }
            if device.failures > 0 {
                retrying += 1;
            }
        }
        let self_hosted_devices = ntfy + unifiedpush;
        let configured = fcm_configured
            || (host_push.allow_self_hosted && (host_push.file_present || self_hosted_devices > 0));
        json!({
            "configured": configured,
            "fcm_configured": fcm_configured,
            "self_hosted_enabled": host_push.allow_self_hosted,
            "bearer_token_configured": host_push.bearer_token_configured,
            "privacy_mode": host_push.privacy_mode.as_str(),
            "channels": {
                "fcm": fcm,
                "ntfy": ntfy,
                "unifiedpush": unifiedpush,
            },
            "devices": state.devices.len(),
            "retrying": retrying,
            "config_path": host_push.path,
            "config_problem": host_push.problem,
        })
    }
}
fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}

fn build_delivery_job(
    device: &Device,
    events: &[kite_agent::notifications::Event],
    privacy: PrivacyMode,
    host_label: Option<&str>,
) -> Value {
    let mut subscription = match device.channel {
        PushChannel::Fcm => json!({
            "channel": "fcm",
            "host_id": device.host_id,
            "token": device.token,
            "project_id": device.project_id,
            "privacy_mode": privacy.as_str(),
        }),
        PushChannel::Ntfy | PushChannel::Unifiedpush => json!({
            "channel": device.channel.as_str(),
            "host_id": device.host_id,
            "endpoint": device.endpoint,
            "privacy_mode": privacy.as_str(),
        }),
    };
    if privacy == PrivacyMode::Labels
        && let Some(label) = host_label
        && !label.is_empty()
    {
        subscription["host_label"] = json!(label);
    }
    // Never forward interaction commands, prompts, or questions into push delivery jobs.
    let safe_events: Vec<Value> = events
        .iter()
        .map(|event| {
            let mut row = json!({
                "id": event.id,
                "kind": event.kind,
                "session_id": event.session_id,
                "created_ms": event.created_ms,
            });
            if privacy == PrivacyMode::Labels && !event.title.is_empty() {
                row["title"] = json!(event.title.chars().take(120).collect::<String>());
            }
            row
        })
        .collect();
    json!({
        "subscription": subscription,
        "events": safe_events,
    })
}

pub(super) fn start(node: &Arc<Node>) -> notifications::Watch {
    let weak = Arc::downgrade(node);
    notifications::Watch(tokio::spawn(async move {
        loop {
            let Some(node) = weak.upgrade() else { return };
            let observation = node.observation_gate.read().await;
            if node.draining() {
                return;
            }
            if let Some(push) = &node.push {
                let config = node
                    .config
                    .current()
                    .unwrap_or_else(|_| node.config.clone());
                let host_push = HostPushConfig::load(&config);
                let host_label = host_push
                    .host_label
                    .clone()
                    .or_else(|| config.machine_name().ok());
                let devices = push
                    .state
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .devices
                    .clone();
                for (key, device) in devices {
                    if device.retry_at > now() {
                        continue;
                    }
                    let (arg1, arg2): (PathBuf, PathBuf) = match device.channel {
                        PushChannel::Fcm => {
                            let Some(account) = config.push_service_account.clone() else {
                                continue;
                            };
                            let Ok(cache) = node
                                .config
                                .socket
                                .parent()
                                .ok_or(Error::Config("missing node directory"))
                                .map(|dir| dir.join("push-oauth.json"))
                            else {
                                continue;
                            };
                            (account, cache)
                        }
                        PushChannel::Ntfy | PushChannel::Unifiedpush => {
                            if !host_push.allow_self_hosted {
                                continue;
                            }
                            let cfg_arg =
                                if host_push.file_present && host_push.bearer_token_configured {
                                    host_push.path.clone()
                                } else {
                                    PathBuf::new()
                                };
                            (cfg_arg, PathBuf::new())
                        }
                    };
                    let Ok(page) = node
                        .notification_journal()
                        .and_then(|journal| journal.page(Some(&device.after)))
                    else {
                        continue;
                    };
                    let events: Vec<_> = page.events.iter().take(4).cloned().collect();
                    if events.is_empty() {
                        if page.cursor != device.after {
                            let mut guard = push.state.lock().unwrap_or_else(|e| e.into_inner());
                            let mut next = guard.clone();
                            if let Some(current) = next.devices.get_mut(&key).filter(|current| {
                                current.channel == device.channel
                                    && current.token == device.token
                                    && current.endpoint == device.endpoint
                                    && current.after == device.after
                            }) {
                                current.after = page.cursor;
                                if push.save(&next).is_ok() {
                                    *guard = next;
                                }
                            }
                        }
                        continue;
                    }
                    let privacy = host_push.effective_privacy(device.privacy_mode);
                    let job = build_delivery_job(&device, &events, privacy, host_label.as_deref());
                    let result = transport(&node, &arg1, &arg2, &job).await;
                    let mut guard = push.state.lock().unwrap_or_else(|e| e.into_inner());
                    // A token/endpoint rotation, channel switch, or removal while running wins.
                    if guard.devices.get(&key).is_none_or(|current| {
                        current.channel != device.channel
                            || current.token != device.token
                            || current.endpoint != device.endpoint
                            || current.after != device.after
                    }) {
                        continue;
                    }
                    let mut next = guard.clone();
                    let current = next.devices.get_mut(&key).expect("checked registration");
                    let results = result.as_ref().ok().and_then(|r| r["results"].as_array());
                    let mut success = 0;
                    let mut removed = false;
                    if let Some(results) = results {
                        for (event, row) in events.iter().zip(results.iter()) {
                            if row["id"] != event.id {
                                break;
                            }
                            match row["status"].as_str() {
                                Some("sent") => success += 1,
                                Some("unregistered") => {
                                    removed = true;
                                    break;
                                }
                                _ => break,
                            }
                        }
                    }
                    if removed {
                        next.devices.remove(&key);
                    } else {
                        if success > 0 {
                            current.after =
                                format!("{}:{}", page.node_id, events[success - 1].sequence);
                        }
                        if success == events.len() {
                            current.failures = 0;
                            current.retry_at = 0;
                        } else {
                            current.failures = current.failures.saturating_add(1);
                            current.retry_at = now() + 30_000 * (1i64 << current.failures.min(6));
                        }
                    }
                    if push.save(&next).is_ok() {
                        *guard = next;
                    }
                }
            }
            drop(observation);
            drop(node);
            tokio::time::sleep(Duration::from_secs(3)).await;
        }
    }))
}
async fn transport(
    node: &Node,
    account_or_config: &Path,
    cache: &Path,
    job: &Value,
) -> Result<Value> {
    let mut command = Command::new(&node.config.bun);
    command
        .arg(&node.config.backend)
        .arg("push")
        .arg(account_or_config)
        .arg(cache)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = command.spawn()?;
    let mut input = child
        .stdin
        .take()
        .ok_or(Error::Protocol("push input unavailable"))?;
    input.write_all(&serde_json::to_vec(job)?).await?;
    input.shutdown().await?;
    drop(input);
    let mut output = child
        .stdout
        .take()
        .ok_or(Error::Protocol("push output unavailable"))?;
    let mut bytes = vec![];
    tokio::time::timeout(Duration::from_secs(45), async {
        (&mut output)
            .take(16 * 1024 + 1)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > 16 * 1024 {
            return Err(Error::Protocol("push output too large"));
        }
        if !child.wait().await?.success() {
            return Err(Error::Protocol("push transport failed"));
        }
        Ok(())
    })
    .await
    .map_err(|_| Error::Protocol("push transport timed out"))??;
    Ok(serde_json::from_slice(&bytes)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use kite_agent::notifications::{Event, Interaction, InteractionKind, Kind};

    fn default_host_push(root: &Path) -> HostPushConfig {
        HostPushConfig {
            path: root.join("push.json"),
            file_present: false,
            allow_self_hosted: true,
            privacy_mode: PrivacyMode::Generic,
            host_label: None,
            bearer_token_configured: false,
            problem: None,
        }
    }

    #[test]
    fn private_registration_rotates_tokens_without_replaying_old_events_and_can_be_revoked() {
        let root = tempfile::tempdir().unwrap();
        let push = Push::open(root.path()).unwrap();
        let host_push = default_host_push(root.path());
        let mut registration = json!({"device_id":"phone","host_id":"host","token":"test-token","project_id":"kite-test"});
        push.register(&registration, "node:7".into(), false, &host_push)
            .unwrap();
        registration["token"] = json!("rotated-token");
        push.register(&registration, "node:20".into(), true, &host_push)
            .unwrap();
        let recovered = Push::open(root.path()).unwrap();
        assert_eq!(
            recovered.state.lock().unwrap().devices["phone/host"].after,
            "node:7"
        );
        assert_eq!(
            fs::metadata(root.path().join("push-devices.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        registration["token"] = Value::Null;
        assert_eq!(
            push.register(&registration, "node:21".into(), true, &host_push)
                .unwrap()["registered"],
            false
        );
        assert_eq!(push.status(true, &host_push)["devices"], 0);
    }

    #[test]
    fn unified_push_and_ntfy_registration_validate_endpoints_preserve_cursor_and_avoid_leaking_secrets()
     {
        let root = tempfile::tempdir().unwrap();
        let push = Push::open(root.path()).unwrap();
        let host_push = default_host_push(root.path());

        // Reject unsafe HTTP endpoints and bare ntfy root
        for bad in [
            json!({"device_id":"phone","host_id":"host","channel":"ntfy","endpoint":"http://example.com/topic"}),
            json!({"device_id":"phone","host_id":"host","channel":"ntfy","endpoint":"http://192.168.1.5/topic"}),
            json!({"device_id":"phone","host_id":"host","channel":"ntfy","endpoint":"https://ntfy.example.com/"}),
            json!({"device_id":"phone","host_id":"host","channel":"unifiedpush","endpoint":"https://u:p@up.example.com/p"}),
            json!({"device_id":"phone","host_id":"host","channel":"unifiedpush","endpoint":"http://169.254.169.254/latest"}),
        ] {
            assert!(
                push.register(&bad, "node:1".into(), false, &host_push)
                    .is_err()
            );
        }

        // Register ntfy over Tailscale HTTP (zero-GMS, no FCM account needed!)
        let res = push
            .register(
                &json!({
                    "device_id": "phone",
                    "host_id": "host",
                    "channel": "ntfy",
                    "endpoint": "http://100.68.139.34:8080/kite-secret-topic",
                    "privacy_mode": "labels"
                }),
                "node:5".into(),
                false,
                &host_push,
            )
            .unwrap();
        assert_eq!(res["configured"], true);
        assert_eq!(res["registered"], true);
        assert_eq!(res["channel"], "ntfy");
        // Host default privacy mode is generic, so labels are gated off until host opts in.
        assert_eq!(res["privacy_mode"], "generic");

        // Explicit FCM revoke must NOT clobber active ntfy registration
        let fcm_revoke = push
            .register(
                &json!({"device_id":"phone","host_id":"host","channel":"fcm","token":null,"project_id":""}),
                "node:9".into(),
                false,
                &host_push,
            )
            .unwrap();
        assert_eq!(fcm_revoke["registered"], false);
        assert_eq!(push.status(false, &host_push)["devices"], 1);
        assert_eq!(push.status(false, &host_push)["channels"]["ntfy"], 1);

        // Status must NEVER leak endpoint URLs or topic secrets
        let status = push.status(false, &host_push);
        assert_eq!(status["configured"], true);
        assert_eq!(status["fcm_configured"], false);
        assert!(!status.to_string().contains("kite-secret-topic"));
        assert!(!status.to_string().contains("100.68.139.34"));

        // Switch to unifiedpush preserving event cursor
        let up = push
            .register(
                &json!({
                    "device_id": "phone",
                    "host_id": "host",
                    "channel": "unifiedpush",
                    "endpoint": "https://up.example.com/UP?token=opaque"
                }),
                "node:99".into(),
                false,
                &host_push,
            )
            .unwrap();
        assert_eq!(up["registered"], true);
        assert_eq!(up["channel"], "unifiedpush");
        assert_eq!(
            push.state.lock().unwrap().devices["phone/host"].after,
            "node:5"
        );
        assert_eq!(push.status(false, &host_push)["channels"]["unifiedpush"], 1);
    }

    #[test]
    fn delivery_job_strips_interaction_bodies_and_respects_privacy_mode() {
        let device = Device {
            channel: PushChannel::Ntfy,
            host_id: "host-1".into(),
            token: String::new(),
            project_id: String::new(),
            endpoint: Some("https://ntfy.example.com/topic".into()),
            privacy_mode: None,
            after: "n:0".into(),
            updated_ms: 1,
            retry_at: 0,
            failures: 0,
        };
        let event = Event {
            id: "a".repeat(64),
            sequence: 1,
            created_ms: 1234,
            session_id: "sess-1".into(),
            title: "Secret Project Title".into(),
            kind: Kind::Attention,
            source: "src".into(),
            interaction: Some(Interaction {
                kind: InteractionKind::Approval,
                id: "req-1".into(),
                turn_id: Some("turn-1".into()),
                command: Some("cat ~/.ssh/id_ed25519".into()),
                cwd: Some("/private".into()),
                question: Some("Approve secret?".into()),
            }),
        };

        let generic = build_delivery_job(
            &device,
            std::slice::from_ref(&event),
            PrivacyMode::Generic,
            Some("Workstation"),
        );
        let generic_text = generic.to_string();
        assert!(!generic_text.contains("Secret Project Title"));
        assert!(!generic_text.contains("Workstation"));
        assert!(!generic_text.contains("id_ed25519"));
        assert!(!generic_text.contains("Approve secret"));

        let labeled =
            build_delivery_job(&device, &[event], PrivacyMode::Labels, Some("Workstation"));
        assert_eq!(labeled["subscription"]["host_label"], "Workstation");
        assert_eq!(labeled["events"][0]["title"], "Secret Project Title");
        let labeled_text = labeled.to_string();
        assert!(!labeled_text.contains("id_ed25519"));
        assert!(!labeled_text.contains("Approve secret"));
    }

    #[test]
    fn host_push_config_enforces_0600_permissions_and_never_leaks_bearer_token() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg = super::super::tests::config(root.path());
        let node_cfg_path = root.path().join("node.json");
        cfg.source_path = Some(node_cfg_path);
        let push_cfg_path = root.path().join("push.json");

        // Missing file -> safe defaults
        let defaults = HostPushConfig::load(&cfg);
        assert!(!defaults.file_present);
        assert!(defaults.allow_self_hosted);
        assert_eq!(defaults.privacy_mode, PrivacyMode::Generic);
        assert!(!defaults.bearer_token_configured);
        assert!(defaults.problem.is_none());

        // Valid 0600 config
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&push_cfg_path)
            .unwrap();
        file.write_all(
            br#"{"version":1,"allow_self_hosted":true,"privacy_mode":"labels","host_label":"DevBox","bearer_token":"top-secret-token"}"#,
        )
        .unwrap();
        let loaded = HostPushConfig::load(&cfg);
        assert!(loaded.file_present);
        assert!(loaded.allow_self_hosted);
        assert_eq!(loaded.privacy_mode, PrivacyMode::Labels);
        assert_eq!(loaded.host_label.as_deref(), Some("DevBox"));
        assert!(loaded.bearer_token_configured);
        assert!(loaded.problem.is_none());

        // Loose permissions fail closed without modifying the file
        fs::set_permissions(&push_cfg_path, fs::Permissions::from_mode(0o644)).unwrap();
        let insecure = HostPushConfig::load(&cfg);
        assert!(!insecure.allow_self_hosted);
        assert!(!insecure.bearer_token_configured);
        assert!(insecure.problem.as_deref().unwrap().contains("0600"));
    }

    #[tokio::test]
    async fn host_node_push_register_and_outbound_payload_round_trip_through_core() {
        let root = tempfile::tempdir().unwrap();
        let push = Push::open(root.path()).unwrap();
        let host_push = HostPushConfig {
            path: root.path().join("push.json"),
            file_present: true,
            allow_self_hosted: true,
            privacy_mode: PrivacyMode::Labels,
            host_label: Some("wen-h255".into()),
            bearer_token_configured: false,
            problem: None,
        };

        // 1. Core -> Host push-register round-trip for ntfy, unifiedpush, and fcm (register + revoke).
        for req in [
            crate::PushRegistrationRequest {
                device_id: "phone-1".into(),
                channel: crate::PushChannel::Ntfy,
                token: None,
                project_id: String::new(),
                endpoint: Some("https://ntfy.sh/kite-wave1".into()),
                privacy_mode: crate::PushPrivacyMode::Labels,
            },
            crate::PushRegistrationRequest {
                device_id: "phone-2".into(),
                channel: crate::PushChannel::UnifiedPush,
                token: None,
                project_id: String::new(),
                endpoint: Some("http://100.68.139.34:8080/up".into()),
                privacy_mode: crate::PushPrivacyMode::Generic,
            },
            crate::PushRegistrationRequest {
                device_id: "phone-3".into(),
                channel: crate::PushChannel::Fcm,
                token: Some("fcm-token-12345678".into()),
                project_id: "kite-proj".into(),
                endpoint: None,
                privacy_mode: crate::PushPrivacyMode::Generic,
            },
        ] {
            let wire_bytes = crate::core::build_push_register_payload("host-1", &req).unwrap();
            let params: Value = serde_json::from_slice(&wire_bytes).unwrap();
            let response = push
                .register(&params, "node:10".into(), true, &host_push)
                .unwrap();
            assert_eq!(response["configured"], true);
            assert_eq!(response["registered"], true);
            let parsed_channel: crate::PushChannel =
                serde_json::from_value(response["channel"].clone()).unwrap();
            let parsed_privacy: crate::PushPrivacyMode =
                serde_json::from_value(response["privacy_mode"].clone()).unwrap();
            assert_eq!(parsed_channel, req.channel);
            assert_eq!(parsed_privacy, req.privacy_mode);
        }

        // 2. Host delivery job -> outbound webhook JSON -> Core receive_push_payload round-trip.
        let device = push.state.lock().unwrap().devices["phone-1/host-1"].clone();
        let event_id = "d".repeat(64);
        let event = kite_agent::notifications::Event {
            id: event_id.clone(),
            sequence: 11,
            created_ms: 1733640000999,
            session_id: "sess-wave1".into(),
            title: "Wave 1 Review".into(),
            kind: kite_agent::notifications::Kind::Question,
            source: "turn-1".into(),
            interaction: Some(kite_agent::notifications::Interaction {
                kind: kite_agent::notifications::InteractionKind::Question,
                id: "q-1".into(),
                turn_id: Some("turn-1".into()),
                command: Some("secret-cmd".into()),
                cwd: Some("/secret/dir".into()),
                question: Some("secret prompt?".into()),
            }),
        };
        let job = build_delivery_job(&device, &[event], PrivacyMode::Labels, Some("wen-h255"));
        // Verify host stripped interaction body from job before outbound formatting.
        let job_str = job.to_string();
        assert!(!job_str.contains("secret-cmd"));
        assert!(!job_str.contains("secret prompt"));

        let row = &job["events"][0];
        let sub = &job["subscription"];
        let outbound_webhook = json!({
            "version": 1,
            "kite_notice_id": format!("{}/{}", sub["host_id"].as_str().unwrap(), row["id"].as_str().unwrap()),
            "kind": row["kind"],
            "host_id": sub["host_id"],
            "session_id": row["session_id"],
            "created_ms": row["created_ms"],
            "host_label": sub["host_label"],
            "session_title": row["title"],
        });

        struct NoSecrets;
        impl crate::SecretStorage for NoSecrets {
            fn read(&self, _: &str) -> std::result::Result<Option<Vec<u8>>, String> {
                Ok(None)
            }
            fn write(&self, _: &str, _: &[u8]) -> std::result::Result<(), String> {
                Ok(())
            }
        }
        struct NoObserver;
        impl crate::Observer for NoObserver {
            fn changed(&self, _: crate::Snapshot) {}
        }

        let store_dir = tempfile::tempdir().unwrap();
        let client = crate::ClientCore::new(Arc::new(NoSecrets), Arc::new(NoObserver));
        client
            .initialize(
                store_dir.path().into(),
                "wire-test".into(),
                crate::LegacyImport {
                    source: "wire-test".into(),
                    host: Some(crate::SavedHost {
                        id: "host-1".into(),
                        host: "wen-h255.ts.net".into(),
                        port: 22,
                        username: "kite".into(),
                        terminal_path: None,
                        stream_host: None,
                        sunshine_port: 47989,
                    }),
                    trusted_keys: vec![],
                },
            )
            .await
            .unwrap();

        let notice = client
            .receive_push_payload(outbound_webhook.to_string())
            .await
            .unwrap();
        assert_eq!(notice.id, format!("host-1/{event_id}"));
        assert_eq!(notice.host_id, "host-1");
        assert_eq!(notice.host_label, "wen-h255.ts.net");
        assert_eq!(notice.session_id, "sess-wave1");
        assert_eq!(notice.title, "Wave 1 Review");
        assert_eq!(notice.kind, crate::AgentNoticeKind::Question);
        assert_eq!(notice.created_ms, 1733640000999);
        assert!(notice.interaction.is_none());
        // Cold push before catalog arrives is outside L -> persisted read & alerted (B-9).
        assert!(notice.read);
        assert!(notice.alerted);
        assert_eq!(client.snapshot().unread_total, 0);
        assert_eq!(client.notifications().len(), 1);
    }
}
