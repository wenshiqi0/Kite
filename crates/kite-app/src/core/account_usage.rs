use super::*;
use kite_agent::usage::AccountUsageRow;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostAccountUsageStatus {
    Ready,
    Offline,
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HostAccountUsage {
    pub host_id: String,
    pub host: String,
    pub status: HostAccountUsageStatus,
    pub providers: Vec<AccountUsageRow>,
}

pub(crate) fn parse_host_account_usage(bytes: &[u8]) -> Result<Vec<AccountUsageRow>, AppError> {
    if bytes.is_empty() || bytes.len() > 256 * 1024 {
        return Err(AppError::State("host account usage unavailable".into()));
    }
    let mut profiles: Vec<AccountUsageRow> = serde_json::from_slice(bytes)
        .map_err(|_| AppError::State("invalid host account usage".into()))?;
    if profiles.len() > 16
        || profiles.iter().any(|row| {
            row.provider.is_empty() || row.provider.len() > 64 || row.usage.buckets.len() > 64
        })
    {
        return Err(AppError::State("host account usage exceeds limits".into()));
    }
    for row in &mut profiles {
        if let Some(label) = row.account_label.as_deref() {
            row.account_label = kite_agent::usage::sanitize_account_label(Some(label))
                .map_err(|_| AppError::State("invalid account usage label".into()))?;
        }
    }
    Ok(profiles)
}

impl AppCore {
    pub(super) async fn read_host_account_usage(&self) -> Result<Vec<AccountUsageRow>, AppError> {
        let generation = self.generation.load(Ordering::SeqCst);
        let connection = self.connection()?;
        let output = tokio::time::timeout(
            Duration::from_secs(28),
            connection
                .ssh
                .exec("\"$HOME/.local/bin/kite-node\" account-usage", &[]),
        )
        .await
        .map_err(|_| AppError::State("host account usage timed out".into()))??;
        if self.generation.load(Ordering::SeqCst) != generation || output.exit_status != Some(0) {
            return Err(AppError::State("host account usage unavailable".into()));
        }
        parse_host_account_usage(&output.stdout)
    }
}
