use super::*;
use crate::resources::HostResources;

impl AppCore {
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
                .fetch_resources(&connection, connection.generation, true)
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
            "\"$HOME/.local/bin/kite-node\" resources --summary --compressed"
        } else {
            "\"$HOME/.local/bin/kite-node\" resources --compressed"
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
