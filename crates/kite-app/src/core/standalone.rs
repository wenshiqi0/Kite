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

impl StandaloneSettings {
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

impl AppCore {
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

    /// The owner configuration can differ from the model and approval mode actually
    /// used by ACP. Apply only the current record's values, after local edits.
    pub(super) fn resolve_chat_selection(
        &self,
        conversation: &ConversationKey,
        client: &ChatClient,
        local: Option<Selection>,
    ) -> Selection {
        let book = lock(&self.session_book);
        let Some(record) = sessions::saved_record(conversation, &book) else {
            return local.unwrap_or_else(|| client.initial.clone());
        };
        let Some(source) = record.delegation.as_ref().filter(|d| {
            d.parent.is_none()
                && d.spawned_by.is_some()
                && record.reference.as_ref().is_some_and(|r| {
                    r.kind == "id" && r.agent == record.provider && r.value == client.thread
                })
        }) else {
            return local.unwrap_or_else(|| client.initial.clone());
        };
        let Some(acp) = &record.acp_selection else {
            return local.unwrap_or_else(|| client.initial.clone());
        };
        let mut selected = local.unwrap_or_else(|| {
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
        });
        // Mirror only advertised owner options. Never infer approval from the
        // editable defaults or persist inherited permission in chat-settings.
        let automatic = match source.policy {
            DelegationPolicy::Auto => source.inherited_from_parent == Some(true),
            DelegationPolicy::IsolatedAuto => source.worktree_isolated == Some(true),
            _ => false,
        };
        let (id, values): (_, &[&str]) = match (record.provider.as_str(), automatic) {
            ("codex", true) => ("approval_policy", &["never"]),
            ("codex", false) => ("approval_policy", &["on-request"]),
            ("antigravity" | "pi", true) => ("tool_permission", &["turbo"]),
            ("antigravity" | "pi", false) => ("tool_permission", &["default"]),
            ("ply", true) => ("approval_mode", &["bypass", "auto"]),
            ("ply", false) => ("approval_mode", &["ask"]),
            _ => return selected,
        };
        if let Some(setting) = client.settings.iter().find(|s| s.id == id)
            && let Some(value) = values
                .iter()
                .find(|value| setting.options.iter().any(|o| o.value == **value))
        {
            selected
                .settings
                .entry(id.into())
                .or_insert_with(|| (*value).into());
        }
        selected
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
