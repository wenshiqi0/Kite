use super::*;
use crate::resources::HostResources;

// Keep placement samples fresh without redownloading historical charts in chat.
const RESOURCE_SUMMARY_INTERVAL: Duration = Duration::from_secs(10);
const RESOURCE_RETRY_INTERVAL: Duration = Duration::from_secs(3);
const RESOURCE_MIN_GAP: Duration = Duration::from_secs(2);

fn next_resource_poll(
    started: tokio::time::Instant,
    finished: tokio::time::Instant,
    succeeded: bool,
) -> tokio::time::Instant {
    if succeeded {
        (started + RESOURCE_SUMMARY_INTERVAL).max(finished + RESOURCE_MIN_GAP)
    } else {
        finished + RESOURCE_RETRY_INTERVAL
    }
}

impl AppCore {
    pub(super) async fn poll_resources(
        self: Arc<Self>,
        connection: Arc<Connected>,
        generation: u64,
    ) {
        let mut interest = self.workspace_interest.subscribe();
        while self.generation.load(Ordering::SeqCst) == generation && !connection.ssh.is_closed() {
            let started = tokio::time::Instant::now();
            let observed = interest.borrow_and_update().resources;
            let summary = connection.supports_resource_summary && !observed;
            let succeeded = self.fetch_resources(&connection, generation, summary).await;
            let next = next_resource_poll(started, tokio::time::Instant::now(), succeeded);
            tokio::select! {
                _ = tokio::time::sleep_until(next) => {},
                _ = interest.wait_for(|interest| interest.resources != observed) => {},
            }
        }
    }
    pub(super) fn install_resources(
        &self,
        host: &str,
        generation: u64,
        mut profile: HostResources,
        summary: bool,
    ) {
        if self.generation.load(Ordering::SeqCst) != generation {
            return;
        }
        self.update(|state| {
            if state.selected_host.as_deref() == Some(host)
                && state.connection == ConnectionPhase::Connected
            {
                if profile.available
                    && let Some(current) = state.host_resources.as_mut().filter(|p| p.available)
                {
                    if profile.sampled_at_ms < current.sampled_at_ms {
                        if !summary {
                            current.history = profile.history;
                            current.processes = profile.processes;
                        }
                        return;
                    }
                    if summary {
                        profile.history = std::mem::take(&mut current.history);
                        profile.processes = std::mem::take(&mut current.processes);
                    }
                }
                if !profile.available {
                    state.resources_observed_at = None;
                } else if state.host_resources.as_ref().map(|old| old.sampled_at_ms)
                    != Some(profile.sampled_at_ms)
                {
                    state.resources_observed_at = Some(Instant::now());
                }
                state.host_resources = Some(profile);
            }
        });
    }

    pub(super) async fn refresh_resources(&self, connection: &Connected, generation: u64) {
        let _ = self.fetch_resources(connection, generation, false).await;
    }

    pub(super) async fn refresh_resource_summary(&self) {
        if let Ok(connection) = self.connection() {
            let _ = self
                .fetch_resources(
                    &connection,
                    connection.generation,
                    connection.supports_resource_summary,
                )
                .await;
        }
    }

    async fn fetch_resources(
        &self,
        connection: &Connected,
        generation: u64,
        summary: bool,
    ) -> bool {
        let command = if summary {
            "\"$HOME/.local/bin/kite-node\" resources --summary"
        } else {
            "\"$HOME/.local/bin/kite-node\" resources"
        };
        let result = async {
            let output =
                composer::read_compressed_json(&connection.ssh, command, 256 * 1024).await?;
            serde_json::from_slice::<HostResources>(&output)
                .map_err(|e| AppError::State(e.to_string()))
        }
        .await;
        let succeeded = result.is_ok();
        let profile = match result {
            Ok(profile) => profile,
            Err(error) => HostResources {
                problem: Some(error.to_string()),
                ..HostResources::default()
            },
        };
        self.install_resources(&connection.host.id, generation, profile, summary);
        succeeded
    }

    pub async fn refresh_host_resources(self: &Arc<Self>) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let connection = core.connection()?;
            core.refresh_resources(&connection, core.generation.load(Ordering::SeqCst))
                .await;
            Ok(())
        })
        .await
    }

    pub async fn set_agent_memory_limit(
        self: &Arc<Self>,
        host_id: String,
        bytes: u64,
    ) -> Result<(), AppError> {
        let core = self.clone();
        dispatch(async move {
            let _operation = core.operations.lock().await;
            let connection = core.connection()?;
            if connection.host.id != host_id {
                return Err(AppError::State(
                    "resource operation belongs to another host".into(),
                ));
            }
            let generation = core.generation.load(Ordering::SeqCst);
            let command = format!("\"$HOME/.local/bin/kite-node\" resource-limit --bytes {bytes}");
            let result = connection.ssh.exec(&command, &[]).await?;
            if result.exit_status != Some(0) {
                core.refresh_resources(&connection, generation).await;
                return Err(AppError::State(
                    "host rejected the agent memory budget".into(),
                ));
            }
            let profile: HostResources = serde_json::from_slice(&result.stdout)
                .map_err(|e| AppError::State(e.to_string()))?;
            core.install_resources(&host_id, generation, profile, false);
            Ok(())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resource_poll_paces_from_start_and_retries_faster_on_error() {
        let started = tokio::time::Instant::now();
        let fast = started + Duration::from_secs(1);
        assert_eq!(
            next_resource_poll(started, fast, true),
            started + RESOURCE_SUMMARY_INTERVAL
        );
        let slow = started + Duration::from_secs(9);
        assert_eq!(
            next_resource_poll(started, slow, true),
            slow + RESOURCE_MIN_GAP
        );
        assert_eq!(
            next_resource_poll(started, fast, false),
            fast + RESOURCE_RETRY_INTERVAL
        );
    }
}
