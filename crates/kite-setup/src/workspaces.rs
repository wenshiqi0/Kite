//! Allowed workspace root management for Git worktree discovery (`kite-setup workspaces`).
//!
//! Manages private `~/.config/kite/workspaces.json` (0600) and inspects fallback
//! `--workspace` roots declared in `~/.config/systemd/user/kite-acp.service`.

use crate::{Result, SetupError, atomic_write, user_home};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Component, Path, PathBuf},
};

const MAX_ROOTS: usize = 32;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct WorkspacesConfigFile {
    version: u32,
    roots: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct WorkspacesReport {
    pub config_path: String,
    pub config_exists: bool,
    pub config_permissions_ok: bool,
    pub configured_roots: Vec<String>,
    pub acp_fallback_roots: Vec<String>,
    pub effective_roots: Vec<String>,
    pub problems: Vec<String>,
}

fn default_paths(
    config_override: Option<&Path>,
    acp_unit_override: Option<&Path>,
) -> Result<(PathBuf, PathBuf)> {
    let home = user_home()?;
    let config_path = config_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".config/kite/workspaces.json"));
    let acp_unit_path = acp_unit_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".config/systemd/user/kite-acp.service"));
    Ok((config_path, acp_unit_path))
}

fn validate_root_str(raw: &str) -> Result<()> {
    if raw.is_empty() || raw.len() > 1024 || raw.chars().any(char::is_control) {
        return Err(SetupError::Config("invalid workspace root path".into()));
    }
    let path = Path::new(raw);
    if !path.is_absolute()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(SetupError::Config(
            "workspace root must be an absolute path without `..`".into(),
        ));
    }
    Ok(())
}

fn parse_acp_unit_workspaces(unit_path: &Path) -> Vec<String> {
    let Ok(text) = fs::read_to_string(unit_path) else {
        return Vec::new();
    };
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        let Some(rest) = trimmed.strip_prefix("ExecStart=") else {
            continue;
        };
        let tokens: Vec<&str> = rest.split_whitespace().collect();
        let mut i = 0;
        while i < tokens.len() {
            if tokens[i] == "--workspace"
                && let Some(raw) = tokens.get(i + 1)
            {
                let clean = raw.trim_matches(|c| c == '\'' || c == '"');
                if validate_root_str(clean).is_ok()
                    && let Ok(canon) = fs::canonicalize(clean)
                    && canon.is_dir()
                {
                    let s = canon.to_string_lossy().into_owned();
                    if seen.insert(s.clone()) {
                        out.push(s);
                    }
                }
                i += 2;
                continue;
            }
            i += 1;
        }
    }
    out
}

fn load_config_file(path: &Path) -> (bool, bool, Vec<String>, Vec<String>) {
    let mut problems = Vec::new();
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return (false, true, Vec::new(), problems);
        }
        Err(_) => {
            problems.push("workspaces.json is unreadable".into());
            return (true, false, Vec::new(), problems);
        }
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        problems.push("workspaces.json must be a regular non-symlink file".into());
        return (true, false, Vec::new(), problems);
    }
    let perms_ok = meta.permissions().mode() & 0o077 == 0;
    if !perms_ok {
        problems.push("workspaces.json must have 0600 permissions".into());
    }
    if meta.len() > 64 * 1024 {
        problems.push("workspaces.json exceeds 64 KiB limit".into());
        return (true, perms_ok, Vec::new(), problems);
    }
    let bytes = match fs::read(path) {
        Ok(b) => b,
        Err(_) => {
            problems.push("workspaces.json is unreadable".into());
            return (true, perms_ok, Vec::new(), problems);
        }
    };
    let parsed: WorkspacesConfigFile = match serde_json::from_slice(&bytes) {
        Ok(v) => v,
        Err(_) => {
            problems.push("workspaces.json is not valid JSON".into());
            return (true, perms_ok, Vec::new(), problems);
        }
    };
    if parsed.version != 1 {
        problems.push(format!(
            "unsupported workspaces.json version {}",
            parsed.version
        ));
    }
    if parsed.roots.len() > MAX_ROOTS {
        problems.push(format!("workspaces.json exceeds {MAX_ROOTS} root limit"));
    }
    for root in &parsed.roots {
        if let Err(err) = validate_root_str(root) {
            problems.push(format!("invalid root `{root}`: {err}"));
        } else if !Path::new(root).is_dir() {
            problems.push(format!("configured workspace root does not exist: {root}"));
        }
    }
    (true, perms_ok, parsed.roots, problems)
}

pub fn inspect_workspaces(
    config_override: Option<&Path>,
    acp_unit_override: Option<&Path>,
) -> Result<WorkspacesReport> {
    let (config_path, acp_unit_path) = default_paths(config_override, acp_unit_override)?;
    let (config_exists, config_permissions_ok, configured_roots, problems) =
        load_config_file(&config_path);
    let acp_fallback_roots = parse_acp_unit_workspaces(&acp_unit_path);

    let effective_roots = if config_exists {
        if !config_permissions_ok {
            Vec::new()
        } else {
            let mut seen = BTreeSet::new();
            let mut out = Vec::new();
            for root in &configured_roots {
                if validate_root_str(root).is_ok()
                    && let Ok(canon) = fs::canonicalize(root)
                    && canon.is_dir()
                {
                    let s = canon.to_string_lossy().into_owned();
                    if seen.insert(s.clone()) {
                        out.push(s);
                    }
                }
            }
            out
        }
    } else {
        acp_fallback_roots.clone()
    };

    Ok(WorkspacesReport {
        config_path: config_path.to_string_lossy().into_owned(),
        config_exists,
        config_permissions_ok,
        configured_roots,
        acp_fallback_roots,
        effective_roots,
        problems,
    })
}

fn load_editable_roots(config_path: &Path) -> Result<Vec<String>> {
    match fs::symlink_metadata(config_path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(SetupError::Config(
                    "workspaces.json must be a regular non-symlink file".into(),
                ));
            }
            let bytes = fs::read(config_path)?;
            let parsed: WorkspacesConfigFile = serde_json::from_slice(&bytes)?;
            if parsed.version != 1 {
                return Err(SetupError::Config(format!(
                    "unsupported workspaces.json version {}",
                    parsed.version
                )));
            }
            Ok(parsed.roots)
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(err) => Err(SetupError::Io(err)),
    }
}

pub fn add_workspace(
    dir: &Path,
    config_override: Option<&Path>,
    acp_unit_override: Option<&Path>,
) -> Result<WorkspacesReport> {
    let raw = dir.to_string_lossy();
    validate_root_str(&raw)?;
    let canon = fs::canonicalize(dir).map_err(|_| {
        SetupError::Config(format!(
            "workspace directory does not exist: {}",
            dir.display()
        ))
    })?;
    if !canon.is_dir() {
        return Err(SetupError::Config(format!(
            "workspace path is not a directory: {}",
            canon.display()
        )));
    }
    let canon_str = canon.to_string_lossy().into_owned();
    let (config_path, acp_unit_path) = default_paths(config_override, acp_unit_override)?;
    let mut roots = load_editable_roots(&config_path)?;
    if !roots.iter().any(|existing| {
        existing == &canon_str || fs::canonicalize(existing).ok().is_some_and(|p| p == canon)
    }) {
        if roots.len() >= MAX_ROOTS {
            return Err(SetupError::Config(format!(
                "workspace roots limit ({MAX_ROOTS}) exceeded"
            )));
        }
        roots.push(canon_str);
    }
    let file = WorkspacesConfigFile { version: 1, roots };
    let mut bytes = serde_json::to_vec_pretty(&file)?;
    bytes.push(b'\n');
    atomic_write(&config_path, &bytes, 0o600)?;
    inspect_workspaces(Some(&config_path), Some(&acp_unit_path))
}

pub fn remove_workspace(
    dir: &Path,
    config_override: Option<&Path>,
    acp_unit_override: Option<&Path>,
) -> Result<WorkspacesReport> {
    let raw = dir.to_string_lossy();
    validate_root_str(&raw)?;
    let target_canon = fs::canonicalize(dir).ok();
    let (config_path, acp_unit_path) = default_paths(config_override, acp_unit_override)?;
    let mut roots = load_editable_roots(&config_path)?;
    roots.retain(|existing| {
        if existing == raw.as_ref() {
            return false;
        }
        if let Some(target) = &target_canon
            && let Ok(existing_canon) = fs::canonicalize(existing)
            && &existing_canon == target
        {
            return false;
        }
        true
    });
    let file = WorkspacesConfigFile { version: 1, roots };
    let mut bytes = serde_json::to_vec_pretty(&file)?;
    bytes.push(b'\n');
    atomic_write(&config_path, &bytes, 0o600)?;
    inspect_workspaces(Some(&config_path), Some(&acp_unit_path))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn workspaces_add_inspect_remove_and_acp_fallback_enforce_0600_privacy() {
        let root = tempfile::tempdir().unwrap();
        let cfg = root.path().join("workspaces.json");
        let unit = root.path().join("kite-acp.service");
        let ws_a = root.path().join("ws-a");
        let ws_b = root.path().join("ws-b");
        fs::create_dir_all(&ws_a).unwrap();
        fs::create_dir_all(&ws_b).unwrap();

        fs::write(
            &unit,
            format!(
                "[Service]\nExecStart=/usr/bin/kite-node acp --workspace {} --port 49940\n",
                ws_a.display()
            ),
        )
        .unwrap();

        // Fallback to kite-acp.service before workspaces.json exists
        let fallback = inspect_workspaces(Some(&cfg), Some(&unit)).unwrap();
        assert!(!fallback.config_exists);
        assert_eq!(
            fallback.effective_roots,
            vec![
                fs::canonicalize(&ws_a)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            ]
        );

        // Add ws_b -> creates 0600 workspaces.json
        let added = add_workspace(&ws_b, Some(&cfg), Some(&unit)).unwrap();
        assert!(added.config_exists);
        assert!(added.config_permissions_ok);
        assert_eq!(
            fs::metadata(&cfg).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            added.effective_roots,
            vec![
                fs::canonicalize(&ws_b)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            ]
        );

        // Idempotent duplicate add
        let dup = add_workspace(&ws_b, Some(&cfg), Some(&unit)).unwrap();
        assert_eq!(dup.configured_roots.len(), 1);

        // Reject relative / traversal paths
        assert!(add_workspace(Path::new("relative/dir"), Some(&cfg), Some(&unit)).is_err());
        assert!(add_workspace(Path::new("/tmp/../etc"), Some(&cfg), Some(&unit)).is_err());

        // Loose permissions are reported and fail closed
        fs::set_permissions(&cfg, fs::Permissions::from_mode(0o644)).unwrap();
        let loose = inspect_workspaces(Some(&cfg), Some(&unit)).unwrap();
        assert!(!loose.config_permissions_ok);
        assert!(loose.effective_roots.is_empty());
        assert!(loose.problems.iter().any(|p| p.contains("0600")));

        // Remove restores 0600 and removes ws_b
        let removed = remove_workspace(&ws_b, Some(&cfg), Some(&unit)).unwrap();
        assert!(removed.config_permissions_ok);
        assert!(removed.configured_roots.is_empty());
    }
}
