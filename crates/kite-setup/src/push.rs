//! Host push notification configuration & diagnostics (`kite-setup push`).
//!
//! Manages private `~/.config/kite/push.json` (0600) for zero-GMS self-hosted channels
//! (`ntfy` / `unifiedpush`) and non-destructively inspects/updates `push_service_account`
//! in `~/.config/kite/node.json`. Never logs or returns secrets, bearer tokens, or endpoints.

use crate::{Result, SetupError, atomic_write, user_home};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Default, Serialize, PartialEq, Eq)]
pub struct PushChannelCounts {
    pub fcm: usize,
    pub ntfy: usize,
    pub unifiedpush: usize,
}

#[derive(Debug, Clone, Serialize)]
pub struct PushFcmDiagnostics {
    pub configured: bool,
    pub service_account_path: Option<String>,
    pub service_account_valid: bool,
    pub project_id: Option<String>,
    pub problem: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PushSelfHostedDiagnostics {
    pub enabled: bool,
    pub bearer_token_configured: bool,
    pub privacy_mode: String,
    pub host_label: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PushRegistryDiagnostics {
    pub path: String,
    pub exists: bool,
    pub devices: usize,
    pub retrying: usize,
    pub channels: PushChannelCounts,
    pub problem: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PushDiagnosticsReport {
    pub config_path: String,
    pub config_exists: bool,
    pub config_permissions_ok: bool,
    pub node_config_path: String,
    pub fcm: PushFcmDiagnostics,
    pub self_hosted: PushSelfHostedDiagnostics,
    pub registry: PushRegistryDiagnostics,
    pub problems: Vec<String>,
}

#[derive(Debug, Clone, Default)]
pub struct PushConfigureOptions {
    pub config_path: Option<PathBuf>,
    pub node_config_path: Option<PathBuf>,
    pub state_dir: Option<PathBuf>,
    pub allow_self_hosted: Option<bool>,
    pub privacy_mode: Option<String>,
    pub host_label: Option<Option<String>>,
    pub bearer_token: Option<Option<String>>,
    pub fcm_service_account: Option<Option<PathBuf>>,
}

fn default_paths(
    config_override: Option<&Path>,
    node_config_override: Option<&Path>,
    state_dir_override: Option<&Path>,
) -> Result<(PathBuf, PathBuf, PathBuf)> {
    let home = user_home()?;
    let config_path = config_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".config/kite/push.json"));
    let node_config_path = node_config_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".config/kite/node.json"));
    let state_dir = state_dir_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".local/state/kite/node"));
    Ok((config_path, node_config_path, state_dir))
}

fn validate_private_regular_file(path: &Path, label: &str) -> std::result::Result<Vec<u8>, String> {
    let meta = fs::symlink_metadata(path).map_err(|_| format!("{label} is unreadable"))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err(format!("{label} must be a regular non-symlink file"));
    }
    if meta.permissions().mode() & 0o077 != 0 {
        return Err(format!("{label} must have 0600 permissions"));
    }
    if meta.len() > 64 * 1024 {
        return Err(format!("{label} exceeds 64 KiB limit"));
    }
    fs::read(path).map_err(|_| format!("{label} is unreadable"))
}

fn validate_fcm_service_account(path: &Path) -> std::result::Result<String, String> {
    if !path.is_absolute() {
        return Err("FCM service account path must be absolute".into());
    }
    let bytes = validate_private_regular_file(path, "FCM service account")?;
    let value: Value =
        serde_json::from_slice(&bytes).map_err(|_| "FCM service account is not valid JSON")?;
    let obj = value
        .as_object()
        .ok_or_else(|| "FCM service account must be a JSON object".to_string())?;
    let project_id = obj
        .get("project_id")
        .and_then(Value::as_str)
        .filter(|s| {
            s.len() >= 5
                && s.len() <= 63
                && s.as_bytes()[0].is_ascii_lowercase()
                && s.bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        })
        .ok_or_else(|| "FCM service account missing valid project_id".to_string())?;
    if obj
        .get("client_email")
        .and_then(Value::as_str)
        .is_none_or(|s| s.is_empty() || !s.contains('@'))
    {
        return Err("FCM service account missing client_email".into());
    }
    if obj
        .get("private_key")
        .and_then(Value::as_str)
        .is_none_or(|s| !s.contains("PRIVATE KEY"))
    {
        return Err("FCM service account missing private_key".into());
    }
    Ok(project_id.to_string())
}

fn inspect_fcm(node_config_path: &Path) -> PushFcmDiagnostics {
    let raw = match fs::read(node_config_path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return PushFcmDiagnostics {
                configured: false,
                service_account_path: None,
                service_account_valid: false,
                project_id: None,
                problem: None,
            };
        }
        Err(_) => {
            return PushFcmDiagnostics {
                configured: false,
                service_account_path: None,
                service_account_valid: false,
                project_id: None,
                problem: Some("node.json is unreadable".into()),
            };
        }
    };
    let parsed: Value = match serde_json::from_slice(&raw) {
        Ok(val) => val,
        Err(_) => {
            return PushFcmDiagnostics {
                configured: false,
                service_account_path: None,
                service_account_valid: false,
                project_id: None,
                problem: Some("node.json is not valid JSON".into()),
            };
        }
    };
    let Some(account_path_str) = parsed
        .get("push_service_account")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return PushFcmDiagnostics {
            configured: false,
            service_account_path: None,
            service_account_valid: false,
            project_id: None,
            problem: None,
        };
    };
    match validate_fcm_service_account(Path::new(account_path_str)) {
        Ok(project_id) => PushFcmDiagnostics {
            configured: true,
            service_account_path: Some(account_path_str.to_string()),
            service_account_valid: true,
            project_id: Some(project_id),
            problem: None,
        },
        Err(problem) => PushFcmDiagnostics {
            configured: true,
            service_account_path: Some(account_path_str.to_string()),
            service_account_valid: false,
            project_id: None,
            problem: Some(problem),
        },
    }
}

fn inspect_registry(state_dir: &Path) -> PushRegistryDiagnostics {
    let path = state_dir.join("push-devices.json");
    let path_str = path.to_string_lossy().into_owned();
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return PushRegistryDiagnostics {
                path: path_str,
                exists: false,
                devices: 0,
                retrying: 0,
                channels: PushChannelCounts::default(),
                problem: None,
            };
        }
        Err(_) => {
            return PushRegistryDiagnostics {
                path: path_str,
                exists: true,
                devices: 0,
                retrying: 0,
                channels: PushChannelCounts::default(),
                problem: Some("push-devices.json is unreadable".into()),
            };
        }
    };
    let parsed: Value = match serde_json::from_slice(&bytes) {
        Ok(value) => value,
        Err(_) => {
            return PushRegistryDiagnostics {
                path: path_str,
                exists: true,
                devices: 0,
                retrying: 0,
                channels: PushChannelCounts::default(),
                problem: Some("push-devices.json is not valid JSON".into()),
            };
        }
    };
    let Some(devices) = parsed.get("devices").and_then(Value::as_object) else {
        return PushRegistryDiagnostics {
            path: path_str,
            exists: true,
            devices: 0,
            retrying: 0,
            channels: PushChannelCounts::default(),
            problem: Some("push-devices.json missing devices map".into()),
        };
    };
    let mut channels = PushChannelCounts::default();
    let mut retrying = 0usize;
    for device in devices.values() {
        match device
            .get("channel")
            .and_then(Value::as_str)
            .unwrap_or("fcm")
        {
            "ntfy" => channels.ntfy += 1,
            "unifiedpush" => channels.unifiedpush += 1,
            _ => channels.fcm += 1,
        }
        if device.get("failures").and_then(Value::as_u64).unwrap_or(0) > 0 {
            retrying += 1;
        }
    }
    PushRegistryDiagnostics {
        path: path_str,
        exists: true,
        devices: devices.len(),
        retrying,
        channels,
        problem: None,
    }
}

pub fn inspect_push_with_paths(
    config_path: &Path,
    node_config_path: &Path,
    state_dir: &Path,
) -> Result<PushDiagnosticsReport> {
    let mut problems = Vec::new();
    let (config_exists, config_permissions_ok, self_hosted) =
        match fs::symlink_metadata(config_path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (
                false,
                true,
                PushSelfHostedDiagnostics {
                    enabled: true,
                    bearer_token_configured: false,
                    privacy_mode: "generic".into(),
                    host_label: None,
                },
            ),
            Err(_) => {
                problems.push("push.json is unreadable".into());
                (
                    true,
                    false,
                    PushSelfHostedDiagnostics {
                        enabled: false,
                        bearer_token_configured: false,
                        privacy_mode: "generic".into(),
                        host_label: None,
                    },
                )
            }
            Ok(meta) => {
                let perms_ok = !meta.file_type().is_symlink()
                    && meta.file_type().is_file()
                    && (meta.permissions().mode() & 0o077 == 0);
                if !perms_ok {
                    problems.push("push.json must be a regular file with 0600 permissions".into());
                }
                match validate_private_regular_file(config_path, "push.json")
                    .and_then(|bytes| {
                        serde_json::from_slice::<Value>(&bytes)
                            .map_err(|_| "push.json is not valid JSON".to_string())
                    })
                    .and_then(|value| {
                        let obj = value
                            .as_object()
                            .ok_or_else(|| "push.json must be a JSON object".to_string())?;
                        let version = obj.get("version").and_then(Value::as_u64).unwrap_or(1);
                        if version != 1 {
                            return Err("unsupported push.json version".into());
                        }
                        let enabled = obj
                            .get("allow_self_hosted")
                            .and_then(Value::as_bool)
                            .unwrap_or(true);
                        let privacy_mode = obj
                            .get("privacy_mode")
                            .and_then(Value::as_str)
                            .unwrap_or("generic");
                        if !matches!(privacy_mode, "generic" | "labels") {
                            return Err("push.json privacy_mode must be generic or labels".into());
                        }
                        let host_label = match obj.get("host_label") {
                            None | Some(Value::Null) => None,
                            Some(Value::String(s)) => {
                                if s.chars().count() > 64 || s.chars().any(char::is_control) {
                                    return Err("push.json host_label is invalid".into());
                                }
                                let trimmed = s.trim();
                                (!trimmed.is_empty()).then(|| trimmed.to_string())
                            }
                            _ => return Err("push.json host_label must be a string".into()),
                        };
                        let bearer_token_configured = match obj.get("bearer_token") {
                            None | Some(Value::Null) => false,
                            Some(Value::String(token)) if token.is_empty() => false,
                            Some(Value::String(token)) => {
                                if token.len() > 4096
                                    || token.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
                                {
                                    return Err("push.json bearer_token is invalid".into());
                                }
                                true
                            }
                            _ => return Err("push.json bearer_token must be a string".into()),
                        };
                        Ok(PushSelfHostedDiagnostics {
                            enabled,
                            bearer_token_configured,
                            privacy_mode: privacy_mode.to_string(),
                            host_label,
                        })
                    }) {
                    Ok(sh) => (true, perms_ok, sh),
                    Err(err) => {
                        if perms_ok {
                            problems.push(err);
                        }
                        (
                            true,
                            perms_ok,
                            PushSelfHostedDiagnostics {
                                enabled: false,
                                bearer_token_configured: false,
                                privacy_mode: "generic".into(),
                                host_label: None,
                            },
                        )
                    }
                }
            }
        };

    let fcm = inspect_fcm(node_config_path);
    if let Some(problem) = &fcm.problem {
        problems.push(format!("fcm: {problem}"));
    }
    let registry = inspect_registry(state_dir);
    if let Some(problem) = &registry.problem {
        problems.push(format!("registry: {problem}"));
    }

    Ok(PushDiagnosticsReport {
        config_path: config_path.to_string_lossy().into_owned(),
        config_exists,
        config_permissions_ok,
        node_config_path: node_config_path.to_string_lossy().into_owned(),
        fcm,
        self_hosted,
        registry,
        problems,
    })
}

pub fn inspect_push(
    config_override: Option<&Path>,
    node_config_override: Option<&Path>,
    state_dir_override: Option<&Path>,
) -> Result<PushDiagnosticsReport> {
    let (config_path, node_config_path, state_dir) =
        default_paths(config_override, node_config_override, state_dir_override)?;
    inspect_push_with_paths(&config_path, &node_config_path, &state_dir)
}

pub fn configure_push(options: &PushConfigureOptions) -> Result<PushDiagnosticsReport> {
    let (config_path, node_config_path, state_dir) = default_paths(
        options.config_path.as_deref(),
        options.node_config_path.as_deref(),
        options.state_dir.as_deref(),
    )?;

    let should_write_push_json = options.allow_self_hosted.is_some()
        || options.privacy_mode.is_some()
        || options.host_label.is_some()
        || options.bearer_token.is_some();

    if should_write_push_json {
        let mut map: Map<String, Value> = if config_path.exists() {
            let bytes = validate_private_regular_file(&config_path, "push.json")
                .map_err(SetupError::Config)?;
            let parsed: Value = serde_json::from_slice(&bytes)?;
            parsed
                .as_object()
                .cloned()
                .ok_or_else(|| SetupError::Config("push.json must be a JSON object".into()))?
        } else {
            let mut defaults = Map::new();
            defaults.insert("version".into(), json!(1));
            defaults.insert("allow_self_hosted".into(), json!(true));
            defaults.insert("privacy_mode".into(), json!("generic"));
            defaults
        };
        map.insert("version".into(), json!(1));

        if let Some(allow) = options.allow_self_hosted {
            map.insert("allow_self_hosted".into(), json!(allow));
        }
        if let Some(mode) = &options.privacy_mode {
            if !matches!(mode.as_str(), "generic" | "labels") {
                return Err(SetupError::Config(
                    "--privacy-mode must be `generic` or `labels`".into(),
                ));
            }
            map.insert("privacy_mode".into(), json!(mode));
        }
        if let Some(label_opt) = &options.host_label {
            match label_opt {
                Some(label) => {
                    let trimmed = label.trim();
                    if trimmed.is_empty()
                        || trimmed.chars().count() > 64
                        || trimmed.chars().any(char::is_control)
                    {
                        return Err(SetupError::Config(
                            "--host-label must be 1..=64 printable characters".into(),
                        ));
                    }
                    map.insert("host_label".into(), json!(trimmed));
                }
                None => {
                    map.remove("host_label");
                }
            }
        }
        if let Some(token_opt) = &options.bearer_token {
            match token_opt {
                Some(token) => {
                    let trimmed = token.trim();
                    if trimmed.is_empty()
                        || trimmed.len() > 4096
                        || trimmed.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
                    {
                        return Err(SetupError::Config(
                            "push bearer token must be 1..=4096 bytes without CR/LF/NUL".into(),
                        ));
                    }
                    map.insert("bearer_token".into(), json!(trimmed));
                }
                None => {
                    map.remove("bearer_token");
                }
            }
        }

        let formatted = format!("{}\n", serde_json::to_string_pretty(&Value::Object(map))?);
        atomic_write(&config_path, formatted.as_bytes(), 0o600)?;
    }

    if let Some(fcm_opt) = &options.fcm_service_account {
        if !node_config_path.exists() {
            return Err(SetupError::Config(format!(
                "node configuration not found at {}; run `kite-setup host` first",
                node_config_path.display()
            )));
        }
        let raw = fs::read(&node_config_path)?;
        let mut node_map = serde_json::from_slice::<Value>(&raw)?
            .as_object()
            .cloned()
            .ok_or_else(|| SetupError::Config("node.json must be a JSON object".into()))?;
        match fcm_opt {
            Some(account_path) => {
                validate_fcm_service_account(account_path).map_err(SetupError::Config)?;
                node_map.insert(
                    "push_service_account".into(),
                    json!(account_path.to_string_lossy()),
                );
            }
            None => {
                node_map.remove("push_service_account");
            }
        }
        let formatted = format!(
            "{}\n",
            serde_json::to_string_pretty(&Value::Object(node_map))?
        );
        atomic_write(&node_config_path, formatted.as_bytes(), 0o600)?;
    }

    inspect_push_with_paths(&config_path, &node_config_path, &state_dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn configures_self_hosted_push_with_0600_and_never_leaks_bearer_or_private_key() {
        let dir = tempfile::tempdir().unwrap();
        let push_cfg = dir.path().join("push.json");
        let node_cfg = dir.path().join("node.json");
        let state_dir = dir.path().join("state");
        let fcm_file = dir.path().join("fcm-sa.json");

        atomic_write(
            &node_cfg,
            br#"{"node_id":"host-1","machine":"devbox","services":[]}"#,
            0o600,
        )
        .unwrap();
        atomic_write(
            &fcm_file,
            br#"{"project_id":"kite-prod-1","client_email":"push@kite.iam.gserviceaccount.com","private_key":"-----BEGIN PRIVATE KEY-----\nSECRET\n-----END PRIVATE KEY-----\n"}"#,
            0o600,
        )
        .unwrap();
        atomic_write(
            &state_dir.join("push-devices.json"),
            br#"{"version":1,"devices":{"d1/h1":{"channel":"ntfy","host_id":"h1","endpoint":"https://ntfy.example/super-secret-topic","after":"n:1","updated_ms":1,"retry_at":0,"failures":0},"d2/h1":{"channel":"fcm","host_id":"h1","token":"secret-fcm-token","project_id":"kite-prod-1","after":"n:1","updated_ms":1,"retry_at":10,"failures":2}}}"#,
            0o600,
        )
        .unwrap();

        let report = configure_push(&PushConfigureOptions {
            config_path: Some(push_cfg.clone()),
            node_config_path: Some(node_cfg.clone()),
            state_dir: Some(state_dir.clone()),
            allow_self_hosted: Some(true),
            privacy_mode: Some("labels".into()),
            host_label: Some(Some("Workstation".into())),
            bearer_token: Some(Some("bearer-secret-999".into())),
            fcm_service_account: Some(Some(fcm_file.clone())),
        })
        .unwrap();

        assert!(report.config_exists);
        assert!(report.config_permissions_ok);
        assert!(report.problems.is_empty());
        assert!(report.self_hosted.enabled);
        assert!(report.self_hosted.bearer_token_configured);
        assert_eq!(report.self_hosted.privacy_mode, "labels");
        assert_eq!(
            report.self_hosted.host_label.as_deref(),
            Some("Workstation")
        );
        assert!(report.fcm.configured);
        assert!(report.fcm.service_account_valid);
        assert_eq!(report.fcm.project_id.as_deref(), Some("kite-prod-1"));
        assert_eq!(report.registry.devices, 2);
        assert_eq!(report.registry.retrying, 1);
        assert_eq!(
            report.registry.channels,
            PushChannelCounts {
                fcm: 1,
                ntfy: 1,
                unifiedpush: 0
            }
        );

        // Verify strict 0600 permissions & non-destructive node.json update
        assert_eq!(
            fs::metadata(&push_cfg).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let node_after: Value = serde_json::from_slice(&fs::read(&node_cfg).unwrap()).unwrap();
        assert_eq!(node_after["node_id"], "host-1");
        assert_eq!(node_after["machine"], "devbox");
        assert_eq!(
            node_after["push_service_account"],
            fcm_file.to_string_lossy().as_ref()
        );

        // Zero secrets in serialized diagnostics report
        let serialized = serde_json::to_string(&report).unwrap();
        assert!(!serialized.contains("bearer-secret-999"));
        assert!(!serialized.contains("PRIVATE KEY"));
        assert!(!serialized.contains("super-secret-topic"));
        assert!(!serialized.contains("secret-fcm-token"));
    }

    #[test]
    fn diagnostics_flag_loose_permissions_without_mutating_files() {
        let dir = tempfile::tempdir().unwrap();
        let push_cfg = dir.path().join("push.json");
        let node_cfg = dir.path().join("node.json");
        let state_dir = dir.path().join("state");

        atomic_write(
            &push_cfg,
            br#"{"version":1,"privacy_mode":"generic"}"#,
            0o644,
        )
        .unwrap();
        let report = inspect_push_with_paths(&push_cfg, &node_cfg, &state_dir).unwrap();
        assert!(!report.config_permissions_ok);
        assert!(!report.self_hosted.enabled);
        assert!(report.problems.iter().any(|p| p.contains("0600")));
    }
}
