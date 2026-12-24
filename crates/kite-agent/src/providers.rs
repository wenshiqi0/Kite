//! Host-verified provider availability and operation metadata; no native UI rules.
use crate::composer::{self, Error};
use kite_ssh::Session;
use kite_terminal::api::Agent;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeSet;
use std::time::Duration;

const MAX_PROVIDERS: usize = 256;
const MAX_AGENTS: usize = 1024;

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

#[derive(Deserialize)]
struct WireScan {
    providers: Vec<Value>,
    agents: Vec<Value>,
}

/// Canonical provider identifier syntax (`^[a-z][a-z0-9_-]{0,63}$`), aligned with host catalog.
pub fn valid_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    (1..=64).contains(&bytes.len())
        && bytes[0].is_ascii_lowercase()
        && bytes[1..]
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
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

fn parse_scan(bytes: &[u8]) -> Result<Scan, Error> {
    validate_scan(serde_json::from_slice(bytes)?)
}

pub fn parse_pushed_scan(value: &Value) -> Result<Scan, Error> {
    validate_scan(WireScan::deserialize(value)?)
}

fn validate_scan(wire: WireScan) -> Result<Scan, Error> {
    if wire.providers.len() > MAX_PROVIDERS || wire.agents.len() > MAX_AGENTS {
        return Err(Error::Invalid("invalid provider inventory"));
    }

    let mut ids = BTreeSet::new();
    let mut providers = Vec::with_capacity(wire.providers.len());
    for entry in wire.providers {
        let Some(id) = entry
            .as_object()
            .and_then(|obj| obj.get("id"))
            .and_then(Value::as_str)
        else {
            return Err(Error::Invalid("invalid provider inventory"));
        };
        if !valid_id(id) || !ids.insert(id.to_owned()) {
            return Err(Error::Invalid("invalid provider inventory"));
        }
        if !registered(id) {
            // Forward compatibility: skip syntactically valid unknown providers advertised by
            // newer hosts instead of rejecting the entire host inventory.
            continue;
        }
        let provider: Provider = serde_json::from_value(entry)
            .map_err(|_| Error::Invalid("invalid provider inventory"))?;
        providers.push(provider);
    }

    let mut agents = Vec::with_capacity(wire.agents.len());
    for entry in wire.agents {
        let Some(agent_id) = entry
            .as_object()
            .and_then(|obj| obj.get("agent"))
            .and_then(Value::as_str)
        else {
            return Err(Error::Invalid("invalid provider inventory"));
        };
        if !valid_id(agent_id) {
            return Err(Error::Invalid("invalid provider inventory"));
        }
        if !registered(agent_id) {
            // Forward compatibility: skip live harness owners belonging to unknown future
            // providers without breaking discovery for known harnesses.
            continue;
        }
        if !harness_owner(agent_id) {
            return Err(Error::Invalid("invalid provider inventory"));
        }
        let agent: Agent = serde_json::from_value(entry)
            .map_err(|_| Error::Invalid("invalid provider inventory"))?;
        if !agent.pane_id.starts_with("kite-harness-") {
            return Err(Error::Invalid("invalid provider inventory"));
        }
        agents.push(agent);
    }

    Ok(Scan { providers, agents })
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
    parse_scan(&output.stdout)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn parse_json(value: Value) -> Result<Scan, Error> {
        parse_scan(&serde_json::to_vec(&value).unwrap())
    }

    #[test]
    fn pi_is_classified_as_a_registered_managed_harness_owner() {
        for id in ["dsh", "ply", "antigravity", "pi"] {
            assert!(harness_owner(id), "{id} should be a harness owner");
            assert!(managed(id), "{id} should be managed");
            assert!(registered(id), "{id} should be registered");
            assert!(valid_id(id), "{id} should match canonical provider syntax");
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
        assert!(valid_id("future_provider-2"));
        assert!(!valid_id(""));
        assert!(!valid_id("UpperCase"));
        assert!(!valid_id("../escape"));
        assert!(!valid_id("1numeric"));
        assert!(!valid_id(&"a".repeat(65)));
    }

    #[test]
    fn scan_validation_accepts_pi_provider_and_harness_agent_and_rejects_invalid_entries() {
        let scanned = parse_json(json!({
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

        // Non-harness pane IDs for registered harness agents must be rejected.
        assert!(matches!(
            parse_json(json!({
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
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));

        // Known non-harness providers (codex/claude) must not appear in harness-scan agents.
        assert!(matches!(
            parse_json(json!({
                "providers": [],
                "agents": [{
                    "terminal_id": "kite-harness-1",
                    "pane_id": "kite-harness-1",
                    "workspace_id": "kite-harness",
                    "tab_id": "kite-harness:1",
                    "agent": "codex",
                    "agent_status": "idle",
                    "revision": 1
                }]
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));

        // Duplicate provider IDs must be rejected (both registered and unknown).
        assert!(matches!(
            parse_json(json!({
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
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));
        assert!(matches!(
            parse_json(json!({
                "providers": [
                    { "id": "acme", "managed_chat": true },
                    { "id": "acme", "managed_chat": true }
                ],
                "agents": []
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));

        // Malformed provider IDs and missing agent IDs must still fail closed.
        for bad_id in ["", "Upper", "../evil", "bad space"] {
            assert!(matches!(
                parse_json(json!({
                    "providers": [{ "id": bad_id, "managed_chat": true }],
                    "agents": []
                })),
                Err(Error::Invalid("invalid provider inventory"))
            ));
            assert!(matches!(
                parse_json(json!({
                    "providers": [],
                    "agents": [{ "agent": bad_id, "pane_id": "kite-harness-1" }]
                })),
                Err(Error::Invalid("invalid provider inventory"))
            ));
        }
        assert!(matches!(
            parse_json(json!({
                "providers": [],
                "agents": [{ "pane_id": "kite-harness-1" }]
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));
        assert!(matches!(
            parse_json(json!({
                "providers": [{
                    "id": "codex",
                    "managed_chat": "not-a-bool"
                }],
                "agents": []
            })),
            Err(Error::Invalid("invalid provider inventory"))
        ));
    }

    #[test]
    fn scan_ignores_unknown_future_providers_and_agents_without_hiding_known_harnesses() {
        let scanned = parse_json(json!({
            "schema_extension": "ignored",
            "providers": [
                {
                    "id": "codex",
                    "managed_chat": true,
                    "models": true,
                    "attachments": true,
                    "skills": true,
                    "usage": true,
                    "pause": true,
                    "terminal": true,
                    "release": true,
                    "future_capability": true
                },
                {
                    "id": "antigravity",
                    "managed_chat": true,
                    "models": true,
                    "attachments": true,
                    "skills": true,
                    "usage": true,
                    "pause": false,
                    "terminal": false,
                    "release": true
                },
                {
                    "id": "future_acme",
                    "managed_chat": true,
                    "models": true,
                    "new_protocol_only_field": { "v": 2 }
                }
            ],
            "agents": [
                {
                    "terminal_id": "kite-harness-antigravity-1",
                    "pane_id": "kite-harness-antigravity-1",
                    "workspace_id": "kite-harness",
                    "tab_id": "kite-harness:1",
                    "agent": "antigravity",
                    "agent_status": "idle",
                    "revision": 2,
                    "agent_session": {
                        "source": "kite:harness",
                        "agent": "antigravity",
                        "kind": "id",
                        "value": "00000000-0000-0000-0000-000000000001"
                    }
                },
                {
                    "terminal_id": "kite-harness-future-1",
                    "pane_id": "kite-harness-future-1",
                    "agent": "future_acme",
                    "future_agent_payload": true
                }
            ]
        }))
        .unwrap();

        let provider_ids: Vec<&str> = scanned.providers.iter().map(|p| p.id.as_str()).collect();
        assert_eq!(provider_ids, vec!["codex", "antigravity"]);
        assert_eq!(scanned.agents.len(), 1);
        assert_eq!(scanned.agents[0].agent.as_deref(), Some("antigravity"));
        assert_eq!(scanned.agents[0].pane_id, "kite-harness-antigravity-1");
    }
}
