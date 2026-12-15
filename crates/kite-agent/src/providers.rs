//! Host-verified provider availability and operation metadata; no native UI rules.
use crate::composer::{self, Error};
use kite_ssh::Session;
use kite_terminal::api::Agent;
use serde::{Deserialize, Serialize};
use std::time::Duration;

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct Provider {
    pub id: String,
    pub managed_chat: bool,
    pub models: bool,
    pub attachments: bool,
    pub skills: bool,
    pub usage: bool,
    pub pause: bool,
    pub terminal: bool,
    #[serde(default)]
    pub release: bool,
}

#[derive(Debug, Deserialize)]
pub struct Scan {
    pub providers: Vec<Provider>,
    pub agents: Vec<Agent>,
}

pub fn harness_owner(id: &str) -> bool {
    matches!(id, "dsh" | "ply" | "antigravity" | "pi")
}

pub fn registered(id: &str) -> bool {
    id == "claude" || managed(id)
}

pub fn managed(id: &str) -> bool {
    id == "codex" || harness_owner(id)
}

fn validate_scan(value: Scan) -> Result<Scan, Error> {
    let mut ids = std::collections::BTreeSet::new();
    if value
        .providers
        .iter()
        .any(|p| !registered(&p.id) || !ids.insert(&p.id))
        || value.agents.len() > 1024
        || value.agents.iter().any(|a| {
            !a.agent.as_deref().is_some_and(harness_owner)
                || !a.pane_id.starts_with("kite-harness-")
        })
    {
        return Err(Error::Invalid("invalid provider inventory"));
    }
    Ok(value)
}

pub async fn scan(ssh: &Session) -> Result<Scan, Error> {
    let output = tokio::time::timeout(
        Duration::from_secs(55),
        ssh.exec(&composer::helper_command("harness-scan"), &[]),
    )
    .await
    .map_err(|_| Error::Timeout)??;
    if output.exit_status != Some(0) || output.stdout.len() > 2 * 1024 * 1024 {
        return Err(Error::Remote("provider discovery failed".into()));
    }
    let value: Scan = serde_json::from_slice(&output.stdout)?;
    validate_scan(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn pi_is_classified_as_a_registered_managed_harness_owner() {
        for id in ["dsh", "ply", "antigravity", "pi"] {
            assert!(harness_owner(id), "{id} should be a harness owner");
            assert!(managed(id), "{id} should be managed");
            assert!(registered(id), "{id} should be registered");
        }
        assert!(!harness_owner("codex"));
        assert!(managed("codex"));
        assert!(registered("codex"));
        assert!(!harness_owner("claude"));
        assert!(!managed("claude"));
        assert!(registered("claude"));
        assert!(!harness_owner("unknown"));
        assert!(!managed("unknown"));
        assert!(!registered("unknown"));
    }

    #[test]
    fn scan_validation_accepts_pi_provider_and_harness_agent_and_rejects_invalid_entries() {
        let valid: Scan = serde_json::from_value(json!({
            "providers": [{
                "id": "pi",
                "managed_chat": true,
                "models": true,
                "attachments": true,
                "skills": true,
                "usage": false,
                "pause": false,
                "terminal": false,
                "release": true
            }],
            "agents": [{
                "terminal_id": "kite-harness-12345678-1234-1234-1234-123456789abc",
                "pane_id": "kite-harness-12345678-1234-1234-1234-123456789abc",
                "workspace_id": "kite-harness",
                "tab_id": "kite-harness:1",
                "agent": "pi",
                "agent_status": "idle",
                "revision": 1,
                "agent_session": {
                    "source": "kite:harness",
                    "agent": "pi",
                    "kind": "id",
                    "value": "12345678-1234-1234-1234-123456789abc"
                }
            }]
        }))
        .unwrap();
        let scanned = validate_scan(valid).unwrap();
        assert_eq!(scanned.providers.len(), 1);
        assert_eq!(
            scanned.providers[0],
            Provider {
                id: "pi".into(),
                managed_chat: true,
                models: true,
                attachments: true,
                skills: true,
                usage: false,
                pause: false,
                terminal: false,
                release: true,
            }
        );
        assert_eq!(scanned.agents.len(), 1);
        assert_eq!(scanned.agents[0].agent.as_deref(), Some("pi"));

        // Non-harness pane IDs for pi agents must be rejected.
        let bad_pane: Scan = serde_json::from_value(json!({
            "providers": [],
            "agents": [{
                "terminal_id": "hc:t1",
                "pane_id": "hc:t1",
                "workspace_id": "default",
                "tab_id": "default:t1",
                "agent": "pi",
                "agent_status": "idle",
                "revision": 1
            }]
        }))
        .unwrap();
        assert!(matches!(
            validate_scan(bad_pane),
            Err(Error::Invalid("invalid provider inventory"))
        ));

        // Duplicate provider IDs must be rejected.
        let duplicate: Scan = serde_json::from_value(json!({
            "providers": [
                {
                    "id": "pi",
                    "managed_chat": true,
                    "models": true,
                    "attachments": true,
                    "skills": true,
                    "usage": false,
                    "pause": false,
                    "terminal": false,
                    "release": true
                },
                {
                    "id": "pi",
                    "managed_chat": true,
                    "models": true,
                    "attachments": true,
                    "skills": true,
                    "usage": false,
                    "pause": false,
                    "terminal": false,
                    "release": true
                }
            ],
            "agents": []
        }))
        .unwrap();
        assert!(matches!(
            validate_scan(duplicate),
            Err(Error::Invalid("invalid provider inventory"))
        ));
    }
}
