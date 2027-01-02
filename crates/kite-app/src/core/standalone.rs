//! Local to this client installation. Workspace runtimes share the same document store.
use super::*;
use serde::{Deserialize, Serialize};

const DOCUMENT: &str = "standalone-defaults";

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct StandaloneDefaults {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub policy: Option<String>,
}

#[derive(Debug)]
pub struct StandaloneProvider {
    pub provider: String,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub models: Vec<composer::Model>,
}

#[derive(Debug)]
pub struct StandaloneSettings {
    pub defaults: StandaloneDefaults,
    pub default_provider: String,
    pub providers: Vec<StandaloneProvider>,
}

fn valid_field(value: Option<&str>, max: usize) -> bool {
    value.is_none_or(|s| {
        !s.trim().is_empty() && s.chars().count() <= max && !s.contains(char::is_control)
    })
}

impl StandaloneDefaults {
    pub(crate) fn validate(&self) -> Result<(), AppError> {
        if !self.provider.as_deref().map_or(
            self.model.is_none() && self.effort.is_none(),
            providers::managed,
        ) || !valid_field(self.model.as_deref(), 256)
            || !valid_field(self.effort.as_deref(), 64)
            || !matches!(
                self.policy.as_deref(),
                None | Some("auto" | "strict" | "human_in_the_loop")
            )
        {
            return Err(AppError::State("invalid standalone defaults".into()));
        }
        Ok(())
    }
}

/// Only menu metadata is kept locally. It is never merged into launch parameters.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct ModelOption {
    id: String,
    name: String,
    efforts: Vec<String>,
}

impl ModelOption {
    fn from_model(model: &composer::Model) -> Self {
        Self {
            id: model.model.clone(),
            name: model.display_name.clone(),
            efforts: model
                .supported_reasoning_efforts
                .iter()
                .map(|e| e.reasoning_effort.clone())
                .collect(),
        }
    }

    fn into_model(self) -> composer::Model {
        composer::Model {
            model: self.id,
            display_name: self.name,
            default_reasoning_effort: String::new(),
            supported_reasoning_efforts: self
                .efforts
                .into_iter()
                .map(|reasoning_effort| composer::Effort {
                    reasoning_effort,
                    description: String::new(),
                })
                .collect(),
            description: String::new(),
            hidden: false,
            is_default: false,
            service_tiers: vec![],
            default_service_tier: None,
            input_modalities: vec![],
        }
    }
}

// Shared by the workspaces of one client. Each provider has at most one pending snapshot.
#[derive(Default)]
pub(super) struct PendingCatalogs(Mutex<BTreeMap<String, Vec<ModelOption>>>);

fn catalog_name(provider: &str) -> String {
    format!("standalone-models-{provider}")
}

impl StandaloneProvider {
    pub(super) fn add_models(&mut self, models: impl IntoIterator<Item = composer::Model>) {
        for mut model in models {
            if !model.hidden
                && valid_field(Some(&model.model), 256)
                && !self.models.iter().any(|other| other.model == model.model)
            {
                // A resumed chat can advertise its current effort as the default
                // for every model. Only Kite's launch preset is predictable here.
                model.default_reasoning_effort.clear();
                self.models.push(model);
            }
        }
    }

    fn finish(&mut self, store: Option<&Store>, pending: &PendingCatalogs) {
        // A real provider list replaces the offline suggestions as a whole. Do not
        // add a bundled effort or retired model to a more restrictive live list.
        if self.models.is_empty() {
            let staged = lock(&pending.0).get(&self.provider).cloned();
            let cached = staged.or_else(|| {
                store?
                    .read_document::<Vec<ModelOption>>(&catalog_name(&self.provider))
                    .ok()
                    .flatten()
            });
            if let Some(models) = cached {
                self.add_models(models.into_iter().map(ModelOption::into_model));
            }
        }
        if self.models.is_empty() {
            // First-run suggestions from agy models and Codex model/list. Hosts
            // always resolve the actual launch, including when no choice was made.
            static CATALOG: OnceLock<BTreeMap<String, Vec<ModelOption>>> = OnceLock::new();
            let builtins = CATALOG.get_or_init(|| {
                serde_json::from_str(include_str!("standalone-models.json"))
                    .expect("standalone model suggestions")
            });
            if let Some(models) = builtins.get(&self.provider) {
                self.add_models(models.iter().cloned().map(ModelOption::into_model));
            }
        }
        if let Some(id) = self.model.as_ref() {
            if let Some(model) = self.models.iter().find(|m| m.model == *id) {
                if !model
                    .supported_reasoning_efforts
                    .iter()
                    .any(|e| Some(&e.reasoning_effort) == self.effort.as_ref())
                {
                    self.effort = None;
                }
            } else if !self.models.is_empty() {
                // The actual fallback is selected by the execution host.
                self.model = None;
                self.effort = None;
            }
        }
    }
}

impl StandaloneSettings {
    pub(super) fn finish_catalog(&mut self, core: &AppCore) {
        let store = lock(&core.store);
        for provider in &mut self.providers {
            provider.finish(store.as_ref(), &core.pending_catalogs);
        }
    }

    pub(super) fn local(defaults: StandaloneDefaults) -> Self {
        // This is the same immutable catalog the CLI uses when no selection is provided.
        let builtins: serde_json::Value =
            serde_json::from_str(include_str!("../../../../kite.defaults.json"))
                .expect("Kite defaults");
        let providers = ["codex", "dsh", "ply", "antigravity", "pi"]
            .into_iter()
            .map(|id| {
                let spec = &builtins["providers"][id];
                StandaloneProvider {
                    provider: id.into(),
                    model: spec["model"].as_str().map(str::to_owned),
                    effort: spec["effort"].as_str().map(str::to_owned),
                    models: Vec::new(),
                }
            })
            .collect();
        Self {
            defaults,
            default_provider: builtins["subtask"]["provider"]
                .as_str()
                .expect("subtask provider")
                .into(),
            providers,
        }
    }
}

fn launch_selection<'a>(
    book: &'a SessionBook,
    conversation: &ConversationKey,
    client: &ChatClient,
) -> Option<&'a kite_agent::sessions::AcpSelection> {
    let record = sessions::saved_record(conversation, book)?;
    let source = record.delegation.as_ref()?;
    let reference = record.reference.as_ref()?;
    let selection = record.acp_selection.as_ref()?;
    (source.parent.is_none()
        && source.spawned_by.is_some()
        && reference.kind == "id"
        && reference.agent == record.provider
        && reference.value == client.thread)
        .then_some(selection)
}

impl AppCore {
    // Stage visible menu metadata at client installation time. The returned job
    // does all disk I/O outside the chat lock and never carries an old snapshot.
    pub(super) fn stage_model_catalog(
        &self,
        provider: &str,
        models: &[composer::Model],
    ) -> Option<impl FnOnce() + use<>> {
        let options: Vec<_> = models
            .iter()
            .filter(|m| !m.hidden && valid_field(Some(&m.model), 256))
            .map(ModelOption::from_model)
            .collect();
        if options.is_empty() {
            return None;
        }
        let pending = self.pending_catalogs.clone();
        let provider = provider.to_owned();
        lock(&pending.0).insert(provider.clone(), options);
        let store = self.store.clone();
        Some(move || {
            // Take the latest snapshot *after* serializing writers. A delayed
            // earlier job may flush a newer catalog, but can never roll it back.
            let guard = lock(&store);
            let Some(options) = lock(&pending.0).remove(&provider) else {
                return;
            };
            let Some(store) = guard.as_ref() else { return };
            let name = catalog_name(&provider);
            if store
                .read_document::<Vec<ModelOption>>(&name)
                .ok()
                .flatten()
                .as_ref()
                == Some(&options)
            {
                return;
            }
            // This is a best-effort cache, never a prerequisite for using a chat.
            let _ = store.write_document(&name, &options);
        })
    }

    pub(super) fn standalone_defaults(
        &self,
        update: Option<StandaloneDefaults>,
    ) -> Result<StandaloneDefaults, AppError> {
        let guard = lock(&self.store);
        let store = guard
            .as_ref()
            .ok_or_else(|| AppError::State("store unavailable".into()))?;
        if let Some(defaults) = update {
            defaults.validate()?;
            if defaults == StandaloneDefaults::default() {
                store.remove_document(DOCUMENT)?;
            } else {
                store.write_document(DOCUMENT, &defaults)?;
            }
            return Ok(defaults);
        }
        let defaults = store
            .read_document::<StandaloneDefaults>(DOCUMENT)?
            .unwrap_or_default();
        defaults.validate()?;
        Ok(defaults)
    }

    // No preferences means the original turn/start payload, including for older local stores.
    pub(super) fn standalone_params(&self) -> Result<Option<serde_json::Value>, AppError> {
        let values = self.standalone_defaults(None)?;
        Ok((values != StandaloneDefaults::default()).then(|| serde_json::json!(values)))
    }

    /// Use the execution host's resolved ACP model until this client edits it.
    pub(super) fn resolve_chat_selection(
        &self,
        conversation: &ConversationKey,
        client: &ChatClient,
        local: Option<Selection>,
    ) -> Selection {
        if let Some(local) = local {
            return local;
        }
        let book = lock(&self.session_book);
        let Some(acp) = launch_selection(&book, conversation, client) else {
            return client.initial.clone();
        };
        let Some(model) = acp
            .model
            .as_ref()
            .filter(|id| client.models.iter().any(|m| &m.model == *id))
        else {
            return client.initial.clone();
        };
        let choice = Selection {
            model: model.clone(),
            effort: acp.effort.clone().unwrap_or_default(),
            service_tier: acp.service_tier.clone(),
            ..Selection::default()
        };
        composer::selection(&client.models, &choice).unwrap_or_else(|_| client.initial.clone())
    }

    pub(super) async fn refresh_standalone_permissions(
        &self,
        conversation: &ConversationKey,
        client: &ChatClient,
    ) {
        let standalone =
            launch_selection(&lock(&self.session_book), conversation, client).is_some();
        if standalone {
            let _ = client.refresh_session_settings().await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standalone_defaults_are_scoped_and_bounded() {
        let mut defaults = StandaloneDefaults::default();
        assert_eq!(serde_json::to_string(&defaults).unwrap(), "{}");
        assert!(defaults.validate().is_ok());
        defaults.model = Some("example".into());
        assert!(defaults.validate().is_err());
        defaults.provider = Some("claude".into());
        assert!(defaults.validate().is_err());
        defaults.provider = Some("codex".into());
        defaults.effort = Some("high".into());
        defaults.policy = Some("auto".into());
        assert!(defaults.validate().is_ok());
        defaults.policy = Some("unknown".into());
        assert!(defaults.validate().is_err());
        defaults.policy = None;
        for invalid in [" ".into(), "a\nb".into(), "x".repeat(65)] {
            defaults.effort = Some(invalid);
            assert!(defaults.validate().is_err());
        }
    }
}
