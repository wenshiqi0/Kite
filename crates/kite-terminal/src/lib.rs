//! Herdr Core discovery and terminal control over the Kite SSH connection.

use std::time::Duration;

use kite_ssh::{Session, SshError};
use serde::{Deserialize, Serialize};

pub mod api;
pub use api::TerminalClient;

/// Capability token for the Herdr Core CLI probe.
pub const HERDR_CORE_CAPABILITY: &str = "herdr-core-cli-v1";

const PROBE_TIMEOUT: Duration = Duration::from_secs(30);

/// Which terminal multiplexing backend a host provides (if any).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TerminalBackendKind {
    HerdrCore,
    #[default]
    None,
}

impl TerminalBackendKind {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::HerdrCore => "herdr_core",
            Self::None => "none",
        }
    }
}

/// Herdr Core availability on a connected host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalBackendCheck {
    pub kind: TerminalBackendKind,
    pub binary_path: Option<String>,
    pub capability: Option<String>,
    pub version: Option<String>,
}

impl TerminalBackendCheck {
    pub fn none() -> Self {
        Self {
            kind: TerminalBackendKind::None,
            binary_path: None,
            capability: None,
            version: None,
        }
    }
}

/// Core executable and version reported by the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeCheck {
    pub terminal_path: String,
    pub capability: String,
    /// First line of `herdr-core --version`, if it printed one.
    pub version: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum CheckError {
    #[error(transparent)]
    Ssh(#[from] SshError),
    #[error("Herdr Core was not found on the host")]
    NotFound,
    #[error("executable at {path} does not support Herdr Core (answered `{capability}`)")]
    Unsupported { path: String, capability: String },
    #[error("timed out while probing for Herdr Core")]
    Timeout,
    #[error("unexpected probe result: {0}")]
    Probe(String),
}

/// Finds `hc` (`herdr-core`) on the host and checks that it speaks the CLI.
pub async fn check_herdr_core(
    session: &Session,
    hc_path: Option<&str>,
) -> Result<BridgeCheck, CheckError> {
    let script = hc_probe_script(hc_path);
    let output = tokio::time::timeout(PROBE_TIMEOUT, session.exec("/bin/sh -s", script.as_bytes()))
        .await
        .map_err(|_| CheckError::Timeout)??;
    parse_hc_probe(&String::from_utf8_lossy(&output.stdout), output.exit_status)
}

/// Probe the configured Core. A host can also run without a terminal runtime.
pub async fn check_terminal_backend(
    session: &Session,
    configured_path: Option<&str>,
) -> Result<TerminalBackendCheck, CheckError> {
    if configured_path.is_some_and(|path| path.is_empty() || path == "none") {
        return Ok(TerminalBackendCheck::none());
    }
    match check_herdr_core(session, configured_path).await {
        Ok(bridge) => {
            return Ok(TerminalBackendCheck {
                kind: TerminalBackendKind::HerdrCore,
                binary_path: Some(bridge.terminal_path),
                capability: Some(bridge.capability),
                version: bridge.version,
            });
        }
        Err(CheckError::Ssh(error)) => return Err(CheckError::Ssh(error)),
        Err(CheckError::Timeout) => return Err(CheckError::Timeout),
        Err(_) => {}
    }
    Ok(TerminalBackendCheck::none())
}

fn hc_probe_script(hc_path: Option<&str>) -> String {
    let candidates = match hc_path {
        Some(path) => format!("emit {}", shell_quote(path)),
        None => HC_DEFAULT_CANDIDATES.to_string(),
    };
    HC_PROBE_TEMPLATE.replace("{candidates}", &candidates)
}

const HC_DEFAULT_CANDIDATES: &str = r#"emit "${HOME:-}/.local/lib/kite/core/0.1.23/herdr-core"
command -v herdr-core 2>/dev/null
"${SHELL:-/bin/sh}" -lc 'command -v herdr-core' </dev/null 2>/dev/null
emit "${HOME:-}/.local/bin/herdr-core"
emit "${HOME:-}/.cargo/bin/herdr-core"
emit /opt/homebrew/bin/herdr-core
emit /usr/local/bin/herdr-core
emit /home/linuxbrew/.linuxbrew/bin/herdr-core
emit "${HOME:-}/.nix-profile/bin/herdr-core"
emit "/etc/profiles/per-user/${USER:-}/bin/herdr-core"
emit /nix/var/nix/profiles/default/bin/herdr-core
emit /run/current-system/sw/bin/herdr-core
command -v hc 2>/dev/null
"${SHELL:-/bin/sh}" -lc 'command -v hc' </dev/null 2>/dev/null
emit "${HOME:-}/.local/bin/hc"
emit "${HOME:-}/.cargo/bin/hc"
emit /opt/homebrew/bin/hc
emit /usr/local/bin/hc
emit /home/linuxbrew/.linuxbrew/bin/hc
emit "${HOME:-}/.nix-profile/bin/hc"
emit "/etc/profiles/per-user/${USER:-}/bin/hc"
emit /nix/var/nix/profiles/default/bin/hc
emit /run/current-system/sw/bin/hc"#;

const HC_PROBE_TEMPLATE: &str = r#"set -f
emit() {
    if [ -n "$1" ] && [ -x "$1" ]; then printf '%s\n' "$1"; fi
}
candidates=$(
{candidates}
)
IFS='
'
for candidate in $candidates; do
    case "$candidate" in
        */mise/shims/hc|*/mise/shims/herdr-core) continue ;;
        /*) ;;
        *) continue ;;
    esac
    [ -x "$candidate" ] || continue
    version=$("$candidate" --version </dev/null 2>/dev/null | head -n 1)
    case "$version" in
        hc\ [0-9]*|herdr-core\ [0-9]*|herdr_core\ [0-9]*)
            printf 'path=%s\n' "$candidate"
            printf 'capability=herdr-core-cli-v1\n'
            printf 'version=%s\n' "$version"
            exit 0
            ;;
    esac
done
exit 127
"#;

fn parse_hc_probe(stdout: &str, exit_status: Option<u32>) -> Result<BridgeCheck, CheckError> {
    parse_probe_for(stdout, exit_status, HERDR_CORE_CAPABILITY)
}

fn parse_probe_for(
    stdout: &str,
    exit_status: Option<u32>,
    expected_capability: &str,
) -> Result<BridgeCheck, CheckError> {
    let field = |name: &str| {
        stdout
            .lines()
            .find_map(|line| line.strip_prefix(name)?.strip_prefix('='))
            .map(str::to_owned)
    };
    match exit_status {
        Some(0) => {
            let terminal_path =
                field("path").ok_or_else(|| CheckError::Probe(stdout.to_owned()))?;
            let capability = field("capability").unwrap_or_default();
            if capability != expected_capability {
                return Err(CheckError::Probe(stdout.to_owned()));
            }
            Ok(BridgeCheck {
                terminal_path,
                capability,
                version: field("version").filter(|version| !version.is_empty()),
            })
        }
        Some(2) => Err(CheckError::Unsupported {
            path: field("path").unwrap_or_default(),
            capability: field("capability").unwrap_or_default(),
        }),
        Some(127) => Err(CheckError::NotFound),
        other => Err(CheckError::Probe(format!(
            "exit status {other:?}, output: {stdout}"
        ))),
    }
}

/// Validates and unwraps an `hc` terminal address (accepts either `t1` or `hc:t1`).
pub fn normalize_handle(target: &str) -> Result<&str, api::ApiError> {
    let raw = target.strip_prefix("hc:").unwrap_or(target);
    if raw.is_empty()
        || raw.len() > 64
        || raw.starts_with('-')
        || !raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'))
    {
        return Err(api::ApiError::Protocol("invalid hc terminal handle"));
    }
    Ok(raw)
}

/// Quotes a value as a single POSIX shell word.
fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_supported_herdr_core_probe() {
        let check = parse_hc_probe(
            "path=/home/a/.local/bin/herdr-core\ncapability=herdr-core-cli-v1\nversion=hc 0.1.23\n",
            Some(0),
        )
        .unwrap();
        assert_eq!(
            check,
            BridgeCheck {
                terminal_path: "/home/a/.local/bin/herdr-core".into(),
                capability: HERDR_CORE_CAPABILITY.into(),
                version: Some("hc 0.1.23".into()),
            }
        );
        assert!(matches!(
            parse_hc_probe("", Some(127)),
            Err(CheckError::NotFound)
        ));
        let default_script = hc_probe_script(None);
        let herdr_core_pos = default_script.find("command -v herdr-core").unwrap();
        let hc_pos = default_script.find("command -v hc").unwrap();
        assert!(herdr_core_pos < hc_pos);
        assert!(default_script.contains("hc\\ [0-9]*|herdr-core\\ [0-9]*"));
        assert!(hc_probe_script(Some("/opt/herdr-core")).contains("emit '/opt/herdr-core'"));
    }

    #[test]
    fn terminal_backend_kind_wire_values_and_none_check() {
        assert_eq!(
            serde_json::to_string(&TerminalBackendKind::HerdrCore).unwrap(),
            "\"herdr_core\""
        );
        assert_eq!(
            serde_json::to_string(&TerminalBackendKind::None).unwrap(),
            "\"none\""
        );
        let none = TerminalBackendCheck::none();
        assert_eq!(none.kind, TerminalBackendKind::None);
        assert!(none.binary_path.is_none());
    }

    #[test]
    fn quotes_explicit_paths() {
        assert_eq!(shell_quote("/opt/it's/hc"), r"'/opt/it'\''s/hc'");
        assert!(hc_probe_script(Some("/x/hc")).contains("emit '/x/hc'"));
    }
}
