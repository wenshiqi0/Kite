//! herdr integration over SSH.
//!
//! herdr ships its own SSH bridges (`herdr remote-api-bridge` and
//! `herdr remote-client-bridge`), so the host never opens a port. The first
//! step is finding a herdr binary on the host that speaks the API bridge.

use std::time::Duration;

use kite_ssh::{Session, SshError};
use serde::{Deserialize, Serialize};

pub mod api;
pub mod hc;
pub use api::TerminalClient;
pub use hc::{HERDR_CORE_CAPABILITY, HcClient};

/// The line `herdr remote-api-bridge --check` prints when the bridge is supported.
pub const API_BRIDGE_CAPABILITY: &str = "herdr-api-bridge-v1";

const PROBE_TIMEOUT: Duration = Duration::from_secs(30);

/// Which terminal multiplexing backend a host provides (if any).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TerminalBackendKind {
    HerdrTui,
    HerdrCore,
    #[default]
    None,
}

impl TerminalBackendKind {
    pub fn as_wire(self) -> &'static str {
        match self {
            Self::HerdrTui => "herdr_tui",
            Self::HerdrCore => "herdr_core",
            Self::None => "none",
        }
    }
}

/// Result of dual terminal backend probing (`HerdrTui` -> `HerdrCore` -> `None`).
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

/// The herdr binary that answered the bridge check.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeCheck {
    pub herdr_path: String,
    pub capability: String,
    /// First line of `herdr --version`, if it printed one.
    pub version: Option<String>,
}

#[derive(Debug, thiserror::Error)]
pub enum CheckError {
    #[error(transparent)]
    Ssh(#[from] SshError),
    #[error("herdr was not found on the host")]
    NotFound,
    #[error("herdr at {path} does not support the API bridge (answered `{capability}`)")]
    Unsupported { path: String, capability: String },
    #[error("timed out while probing for herdr")]
    Timeout,
    #[error("unexpected probe result: {0}")]
    Probe(String),
}

/// Finds herdr on the host and runs `herdr remote-api-bridge --check`.
///
/// With `herdr_path` set, only that binary is tried; otherwise the login
/// shell's `PATH` and the usual install locations are searched.
pub async fn check_api_bridge(
    session: &Session,
    herdr_path: Option<&str>,
) -> Result<BridgeCheck, CheckError> {
    let script = probe_script(herdr_path);
    // The script goes through stdin so the user's login shell, which may not
    // be POSIX, never has to parse it.
    let output = tokio::time::timeout(PROBE_TIMEOUT, session.exec("/bin/sh -s", script.as_bytes()))
        .await
        .map_err(|_| CheckError::Timeout)??;
    parse_probe(&String::from_utf8_lossy(&output.stdout), output.exit_status)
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

/// Probes host terminal backends in preference order:
/// 1. `herdr 0.9.5` (`herdr-api-bridge-v1`) — default backward-compatible path
/// 2. `hc` (`herdr-core` CLI)
/// 3. Graceful [`TerminalBackendKind::None`] (Herdr-free `kite:harness`-only mode)
///
/// Transport errors (`Ssh` / `Timeout`) still propagate as errors.
pub async fn check_terminal_backend(
    session: &Session,
    configured_path: Option<&str>,
) -> Result<TerminalBackendCheck, CheckError> {
    if configured_path.is_some_and(|path| path.is_empty() || path == "none") {
        return Ok(TerminalBackendCheck::none());
    }
    match check_api_bridge(session, configured_path).await {
        Ok(bridge) => {
            return Ok(TerminalBackendCheck {
                kind: TerminalBackendKind::HerdrTui,
                binary_path: Some(bridge.herdr_path),
                capability: Some(bridge.capability),
                version: bridge.version,
            });
        }
        Err(CheckError::Ssh(error)) => return Err(CheckError::Ssh(error)),
        Err(CheckError::Timeout) => return Err(CheckError::Timeout),
        Err(CheckError::NotFound | CheckError::Unsupported { .. } | CheckError::Probe(_)) => {}
    }
    match check_herdr_core(session, configured_path).await {
        Ok(bridge) => {
            return Ok(TerminalBackendCheck {
                kind: TerminalBackendKind::HerdrCore,
                binary_path: Some(bridge.herdr_path),
                capability: Some(bridge.capability),
                version: bridge.version,
            });
        }
        Err(CheckError::Ssh(error)) => return Err(CheckError::Ssh(error)),
        Err(CheckError::Timeout) => return Err(CheckError::Timeout),
        Err(_) => {}
    }
    if configured_path.is_some() {
        match check_herdr_core(session, None).await {
            Ok(bridge) => {
                return Ok(TerminalBackendCheck {
                    kind: TerminalBackendKind::HerdrCore,
                    binary_path: Some(bridge.herdr_path),
                    capability: Some(bridge.capability),
                    version: bridge.version,
                });
            }
            Err(CheckError::Ssh(error)) => return Err(CheckError::Ssh(error)),
            Err(CheckError::Timeout) => return Err(CheckError::Timeout),
            Err(_) => {}
        }
    }
    Ok(TerminalBackendCheck::none())
}

fn probe_script(herdr_path: Option<&str>) -> String {
    let candidates = match herdr_path {
        Some(path) => format!("emit {}", shell_quote(path)),
        None => DEFAULT_CANDIDATES.to_string(),
    };
    PROBE_TEMPLATE.replace("{candidates}", &candidates)
}

fn hc_probe_script(hc_path: Option<&str>) -> String {
    let candidates = match hc_path {
        Some(path) => format!("emit {}", shell_quote(path)),
        None => HC_DEFAULT_CANDIDATES.to_string(),
    };
    HC_PROBE_TEMPLATE.replace("{candidates}", &candidates)
}

const DEFAULT_CANDIDATES: &str = r#"command -v herdr 2>/dev/null
"${SHELL:-/bin/sh}" -lc 'command -v herdr' </dev/null 2>/dev/null
emit "${HOME:-}/.local/bin/herdr"
emit "${HOME:-}/.cargo/bin/herdr"
emit /opt/homebrew/bin/herdr
emit /usr/local/bin/herdr
emit /home/linuxbrew/.linuxbrew/bin/herdr
emit "${HOME:-}/.nix-profile/bin/herdr"
emit "/etc/profiles/per-user/${USER:-}/bin/herdr"
emit /nix/var/nix/profiles/default/bin/herdr
emit /run/current-system/sw/bin/herdr"#;

/// Prints `path=`, `capability=` and `version=` lines for the first candidate
/// whose check answers `herdr-api-bridge-v1`. Exits 2 with the first runnable
/// candidate's answer when none does, and 127 when there is no candidate.
const PROBE_TEMPLATE: &str = r#"set -f
emit() {
    if [ -n "$1" ] && [ -x "$1" ]; then printf '%s\n' "$1"; fi
}
candidates=$(
{candidates}
)
IFS='
'
fallback=
fallback_capability=
for candidate in $candidates; do
    case "$candidate" in
        */mise/shims/herdr) continue ;;
        /*) ;;
        *) continue ;;
    esac
    [ -x "$candidate" ] || continue
    capability=$("$candidate" remote-api-bridge --check </dev/null 2>/dev/null | head -n 1)
    if [ "$capability" = herdr-api-bridge-v1 ]; then
        printf 'path=%s\n' "$candidate"
        printf 'capability=%s\n' "$capability"
        printf 'version=%s\n' "$("$candidate" --version </dev/null 2>/dev/null | head -n 1)"
        exit 0
    fi
    if [ -z "$fallback" ]; then
        fallback=$candidate
        fallback_capability=$capability
    fi
done
if [ -n "$fallback" ]; then
    printf 'path=%s\n' "$fallback"
    printf 'capability=%s\n' "$fallback_capability"
    exit 2
fi
exit 127
"#;

const HC_DEFAULT_CANDIDATES: &str = r#"command -v herdr-core 2>/dev/null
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

fn parse_probe(stdout: &str, exit_status: Option<u32>) -> Result<BridgeCheck, CheckError> {
    parse_probe_for(stdout, exit_status, API_BRIDGE_CAPABILITY)
}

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
            let herdr_path = field("path").ok_or_else(|| CheckError::Probe(stdout.to_owned()))?;
            let capability = field("capability").unwrap_or_default();
            if capability != expected_capability {
                return Err(CheckError::Probe(stdout.to_owned()));
            }
            Ok(BridgeCheck {
                herdr_path,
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

/// Quotes `value` as a single POSIX shell word.
pub(crate) fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_supported_herdr() {
        let check = parse_probe(
            "path=/home/a/.local/bin/herdr\ncapability=herdr-api-bridge-v1\nversion=herdr 0.9.5\n",
            Some(0),
        )
        .unwrap();
        assert_eq!(
            check,
            BridgeCheck {
                herdr_path: "/home/a/.local/bin/herdr".into(),
                capability: API_BRIDGE_CAPABILITY.into(),
                version: Some("herdr 0.9.5".into()),
            }
        );
    }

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
                herdr_path: "/home/a/.local/bin/herdr-core".into(),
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
            serde_json::to_string(&TerminalBackendKind::HerdrTui).unwrap(),
            "\"herdr_tui\""
        );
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
    fn reports_an_old_herdr_as_unsupported() {
        let error = parse_probe("path=/usr/local/bin/herdr\ncapability=\n", Some(2)).unwrap_err();
        assert!(matches!(
            error,
            CheckError::Unsupported { path, capability } if path == "/usr/local/bin/herdr" && capability.is_empty()
        ));
    }

    #[test]
    fn reports_a_missing_herdr() {
        assert!(matches!(
            parse_probe("", Some(127)),
            Err(CheckError::NotFound)
        ));
    }

    #[test]
    fn quotes_explicit_paths() {
        assert_eq!(shell_quote("/opt/it's/herdr"), r"'/opt/it'\''s/herdr'");
        assert!(probe_script(Some("/x/herdr")).contains("emit '/x/herdr'"));
    }
}
