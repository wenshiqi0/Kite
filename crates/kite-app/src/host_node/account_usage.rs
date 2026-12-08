use super::*;
use kite_agent::usage::{self, AccountUsage, Status, Unavailable};
use std::future::Future;

const REFRESH_INTERVAL: Duration = Duration::from_secs(5 * 60);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct HostProviderUsage {
    pub provider: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_label: Option<String>,
    pub usage: AccountUsage,
}

#[derive(Deserialize)]
pub(super) struct Probe {
    provider: String,
    #[serde(default)]
    account_label: Option<String>,
    account: Option<Value>,
    limits: Option<Value>,
}

fn sanitize_account_label(raw: Option<String>) -> Option<String> {
    let label = raw?.trim().to_owned();
    if label.is_empty()
        || label.contains('@')
        || label.chars().count() > 48
        || label.chars().any(char::is_control)
    {
        return None;
    }
    Some(label)
}

fn decode_probe(probe: &Probe, time: i64) -> Option<AccountUsage> {
    let account = probe.account.as_ref()?;
    if probe.provider == "claude" && account["account"]["type"].as_str() == Some("claude") {
        let plan = account["account"]["planType"].as_str().map(str::to_owned);
        if let Some(limits) = probe.limits.as_ref()
            && limits["buckets"].as_array().is_some_and(|b| !b.is_empty())
        {
            let synthetic = json!({"account": {"type": "antigravity", "planType": plan}});
            let value = usage::decode(&synthetic, Some(limits), time).ok()?;
            return (value.buckets.len() <= 64).then_some(value);
        }
        let unavailable = match probe
            .limits
            .as_ref()
            .and_then(|l| l["unavailable"].as_str())
        {
            Some("noAccount") => Unavailable::NoAccount,
            Some("unsupportedAuth") => Unavailable::UnsupportedAuth,
            _ => Unavailable::NoData,
        };
        return Some(AccountUsage {
            status: Status::Unavailable,
            unavailable,
            plan,
            ..Default::default()
        });
    }
    let value = usage::decode(account, probe.limits.as_ref(), time).ok()?;
    (value.buckets.len() <= 64).then_some(value)
}

#[derive(Default)]
struct CacheState {
    last_attempt: Option<Instant>,
    rows: Vec<HostProviderUsage>,
    available: bool,
}

#[derive(Default)]
pub(super) struct AccountUsageCache(Mutex<CacheState>);

impl AccountUsageCache {
    pub async fn read(
        &self,
        fetch: impl Future<Output = Result<Vec<Probe>>>,
    ) -> Result<Vec<HostProviderUsage>> {
        let mut state = self.0.lock().await;
        let now = Instant::now();
        if state
            .last_attempt
            .is_none_or(|last| now.saturating_duration_since(last) >= REFRESH_INTERVAL)
        {
            state.last_attempt = Some(now);
            match fetch.await {
                Ok(probes) => {
                    let old = std::mem::take(&mut state.rows);
                    let time = usage::now_ms();
                    state.rows = probes
                        .into_iter()
                        .map(|probe| {
                            let label = sanitize_account_label(probe.account_label.clone());
                            let decoded = decode_probe(&probe, time);
                            let usage = decoded.unwrap_or_else(|| {
                                let mut value = old
                                    .iter()
                                    .find(|row| row.provider == probe.provider)
                                    .map(|row| row.usage.clone())
                                    .unwrap_or_default();
                                value.mark_failed();
                                value
                            });
                            HostProviderUsage {
                                provider: probe.provider,
                                account_label: label,
                                usage,
                            }
                        })
                        .collect();
                    state.available = true;
                }
                Err(_) => {
                    for row in &mut state.rows {
                        row.usage.mark_failed();
                    }
                    state.available = !state.rows.is_empty();
                }
            }
        }
        if !state.available {
            return Err(Error::Protocol("host account usage unavailable"));
        }
        let time = usage::now_ms();
        Ok(state
            .rows
            .iter()
            .map(|row| HostProviderUsage {
                provider: row.provider.clone(),
                account_label: row.account_label.clone(),
                usage: row.usage.snapshot(time, REFRESH_INTERVAL),
            })
            .collect())
    }
}

pub(super) async fn fetch(node: &Node) -> Result<Vec<Probe>> {
    let config = node.config.current()?;
    let mut command = Command::new(&config.bun);
    command
        .arg(&config.backend)
        .arg("account-usage")
        .envs(&config.environment)
        .env("KITE_HOST_BACKEND_PATH", &node.config.backend);
    let output = bounded_output_with_timeout(command, Duration::from_secs(24)).await?;
    if output.len() > 256 * 1024 {
        return Err(Error::Protocol("account usage exceeds limit"));
    }
    let rows: Vec<Probe> = serde_json::from_slice(&output)?;
    if rows.len() > 4
        || rows.iter().enumerate().any(|(index, row)| {
            !matches!(row.provider.as_str(), "codex" | "antigravity" | "claude")
                || rows[..index].iter().any(|old| old.provider == row.provider)
        })
    {
        return Err(Error::Protocol("invalid account usage providers"));
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn concurrent_reads_share_a_refresh_and_failures_preserve_previous_windows() {
        let cache = AccountUsageCache::default();
        let attempts = AtomicU64::new(0);
        let probe = async {
            attempts.fetch_add(1, Ordering::SeqCst);
            tokio::task::yield_now().await;
            Ok(vec![Probe {
                provider: "codex".into(),
                account_label: Some("Work".into()),
                account: Some(
                    json!({"account":{"type":"chatgpt","planType":"pro","email":"private"}}),
                ),
                limits: Some(
                    json!({"rateLimits":{"limitId":"codex","primary":{"usedPercent":30,"windowDurationMins":300}}}),
                ),
            }])
        };
        let (first, second) = tokio::join!(
            cache.read(probe),
            cache.read(async {
                attempts.fetch_add(1, Ordering::SeqCst);
                Err(Error::Protocol("unexpected duplicate request"))
            })
        );
        let first = first.unwrap();
        assert_eq!(first, second.unwrap());
        assert_eq!(attempts.load(Ordering::SeqCst), 1);
        assert!(!serde_json::to_string(&first).unwrap().contains("private"));
        assert_eq!(first[0].account_label.as_deref(), Some("Work"));
        assert_eq!(
            first[0].usage.buckets[0]
                .primary
                .as_ref()
                .unwrap()
                .remaining_percent,
            70
        );

        cache.0.lock().await.last_attempt = Some(Instant::now() - REFRESH_INTERVAL);
        let failed = cache
            .read(async {
                Ok(vec![Probe {
                    provider: "codex".into(),
                    account_label: Some("Work".into()),
                    account: None,
                    limits: None,
                }])
            })
            .await
            .unwrap();
        assert_eq!(failed[0].usage.status, usage::Status::Failed);
        assert!(failed[0].usage.stale);
        assert_eq!(failed[0].usage.buckets, first[0].usage.buckets);
    }

    #[tokio::test]
    async fn claude_subscription_api_and_account_labels_sanitize_emails_and_preserve_plan() {
        let cache = AccountUsageCache::default();
        let rows = cache
            .read(async {
                Ok(vec![
                    Probe {
                        provider: "claude".into(),
                        account_label: Some("Max-Work".into()),
                        account: Some(json!({"account":{"type":"claude","planType":"max"}})),
                        limits: Some(json!({"rateLimits":{},"unavailable":"noData"})),
                    },
                    Probe {
                        provider: "codex".into(),
                        account_label: Some("leak@example.com".into()),
                        account: Some(json!({"account":{"type":"chatgpt","planType":"pro"}})),
                        limits: Some(
                            json!({"rateLimits":{"limitId":"codex","primary":{"usedPercent":10}}}),
                        ),
                    },
                ])
            })
            .await
            .unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].provider, "claude");
        assert_eq!(rows[0].account_label.as_deref(), Some("Max-Work"));
        assert_eq!(rows[0].usage.status, Status::Unavailable);
        assert_eq!(rows[0].usage.unavailable, Unavailable::NoData);
        assert_eq!(rows[0].usage.plan.as_deref(), Some("max"));
        // Email-like account labels are strictly stripped!
        assert_eq!(rows[1].account_label, None);
        assert!(
            !serde_json::to_string(&rows)
                .unwrap()
                .contains("leak@example.com")
        );

        // Cross-boundary wire round-trip: host_node JSON -> core AccountUsageRow & ControlRoomSummary
        let wire_bytes = serde_json::to_vec(&rows).unwrap();
        let parsed = crate::core::parse_host_account_usage(&wire_bytes).unwrap();
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0].provider, "claude");
        assert_eq!(parsed[0].account_label.as_deref(), Some("Max-Work"));
        assert_eq!(parsed[0].usage.plan.as_deref(), Some("max"));
        assert_eq!(parsed[0].usage.status, Status::Unavailable);
        assert_eq!(parsed[0].usage.unavailable, Unavailable::NoData);
        assert_eq!(parsed[1].provider, "codex");
        assert_eq!(parsed[1].account_label, None);
        assert_eq!(parsed[1].usage.status, Status::Ready);
        let control_room = crate::core::ControlRoomSummary {
            connected_hosts: 1,
            total_hosts: 1,
            working_sessions: 0,
            blocked_sessions: 0,
            pending_action_count: 0,
            unread_count: 0,
            recommended_host_id: Some("host-1".into()),
            hosts: vec![crate::core::ControlRoomHostSummary {
                host_id: "host-1".into(),
                host_label: "wen-h255".into(),
                address: "100.68.139.34:22".into(),
                connection: crate::core::ConnectionPhase::Connected,
                terminal_backend: crate::core::TerminalBackendKind::None,
                active_sessions: 0,
                working_sessions: 0,
                blocked_sessions: 0,
                pending_action_count: 0,
                unread_count: 0,
                placement_score: None,
                telemetry: None,
                account_usage_status: crate::core::HostAccountUsageStatus::Ready,
                providers_usage: parsed,
                usage_updated_ms: Some(1_000),
            }],
        };
        assert_eq!(control_room.hosts[0].providers_usage.len(), 2);
        assert_eq!(
            control_room.hosts[0].providers_usage[0]
                .account_label
                .as_deref(),
            Some("Max-Work")
        );
    }
}
