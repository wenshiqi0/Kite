//! Tailscale node status inspection, SSH enablement, CertDomains detection, and peer discovery.

use crate::{Result, SetupError, find_in_path, is_root, run_cmd, run_cmd_streaming};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiscoveredTailscalePeer {
    pub host_name: String,
    pub short_alias: String,
    pub dns_name: String,
    pub ipv4: Option<String>,
    pub online: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TailscaleInspection {
    pub installed: bool,
    pub backend_state: String,
    pub self_host_name: String,
    pub self_dns_name: String,
    pub self_ipv4: Option<String>,
    pub self_login_name: Option<String>,
    pub self_display_name: Option<String>,
    pub magic_dns_suffix: String,
    pub cert_domains: Vec<String>,
    pub ssh_enabled: bool,
    pub same_user_peers: Vec<DiscoveredTailscalePeer>,
}

pub fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

pub fn user_in_admin_group() -> bool {
    run_cmd("id", &["-Gn"], &[], None).ok().is_some_and(|out| {
        out.stdout_str()
            .split_whitespace()
            .any(|g| matches!(g, "sudo" | "wheel" | "admin"))
    })
}

pub fn run_privileged(program: &Path, args: &[&str], reason: &str) -> Result<()> {
    let prog_str = program.to_string_lossy().into_owned();
    if is_root() {
        return run_cmd_streaming(&prog_str, args, &[("LC_ALL", "C")], None);
    }
    if find_in_path("sudo", &[]).is_some() {
        if run_cmd("sudo", &["-n", "true"], &[], None).is_ok() {
            let mut sudo_args = vec!["-n", prog_str.as_str()];
            sudo_args.extend_from_slice(args);
            return run_cmd_streaming("sudo", &sudo_args, &[("LC_ALL", "C")], None);
        }
        if user_in_admin_group() {
            eprintln!("==> {reason} (via sudo)...");
            let mut sudo_args = vec![prog_str.as_str()];
            sudo_args.extend_from_slice(args);
            return run_cmd_streaming("sudo", &sudo_args, &[("LC_ALL", "C")], None);
        }
    }
    if find_in_path("su", &[]).is_some() {
        let mut quoted = vec![shell_single_quote(&prog_str)];
        for a in args {
            quoted.push(shell_single_quote(a));
        }
        let cmdline = quoted.join(" ");
        eprintln!(
            "==> {reason} (current user is not in sudoers; invoking `su` -- enter root password):"
        );
        return run_cmd_streaming("su", &["-c", &cmdline], &[("LC_ALL", "C")], None);
    }
    Err(SetupError::Config(format!(
        "privileged execution required for `{reason}`, but neither sudo nor su is available"
    )))
}

pub fn derive_short_alias(host_name: &str) -> String {
    let lower = host_name.trim().to_ascii_lowercase();
    if let Some(stripped) = lower.strip_prefix("wen-")
        && !stripped.is_empty()
    {
        return stripped.to_string();
    }
    lower
}

pub fn parse_tailscale_status_json(
    raw: &str,
    ssh_enabled_hint: Option<bool>,
) -> Result<TailscaleInspection> {
    let v: Value = serde_json::from_str(raw)?;
    let backend_state = v
        .get("BackendState")
        .and_then(Value::as_str)
        .unwrap_or("Unknown")
        .to_string();
    let magic_dns_suffix = v
        .get("MagicDNSSuffix")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim_matches('.')
        .to_string();
    let cert_domains = v
        .get("CertDomains")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim_matches('.').to_string())
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();

    let self_node = v.get("Self").unwrap_or(&Value::Null);
    let self_dns_name = self_node
        .get("DNSName")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim_end_matches('.')
        .to_string();
    let self_host_name = self_dns_name
        .split('.')
        .next()
        .filter(|s| !s.is_empty())
        .or_else(|| self_node.get("HostName").and_then(Value::as_str))
        .unwrap_or("")
        .to_string();
    let self_ipv4 = self_node
        .get("TailscaleIPs")
        .and_then(Value::as_array)
        .and_then(|ips| {
            ips.iter()
                .filter_map(Value::as_str)
                .find(|ip| ip.contains('.'))
                .map(ToString::to_string)
        });
    let self_user_id = self_node.get("UserID").and_then(Value::as_i64);
    let (self_login_name, self_display_name) = if let Some(uid) = self_user_id
        && let Some(user_obj) = v.get("User").and_then(|u| u.get(uid.to_string()))
    {
        (
            user_obj
                .get("LoginName")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string),
            user_obj
                .get("DisplayName")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string),
        )
    } else {
        (None, None)
    };

    let mut same_user_peers = Vec::new();
    if let Some(peers_obj) = v.get("Peer").and_then(Value::as_object) {
        for peer in peers_obj.values() {
            let os = peer.get("OS").and_then(Value::as_str).unwrap_or("");
            if matches!(os, "android" | "iOS" | "ios") {
                continue;
            }
            if peer
                .get("Tags")
                .and_then(Value::as_array)
                .is_some_and(|t| !t.is_empty())
            {
                continue;
            }
            if let Some(uid) = self_user_id
                && peer.get("UserID").and_then(Value::as_i64) != Some(uid)
            {
                continue;
            }
            let dns_name = peer
                .get("DNSName")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim_end_matches('.')
                .to_string();
            let host_name = dns_name
                .split('.')
                .next()
                .filter(|s| !s.is_empty())
                .or_else(|| peer.get("HostName").and_then(Value::as_str))
                .unwrap_or("")
                .to_string();
            if host_name.is_empty() || host_name == self_host_name {
                continue;
            }
            let ipv4 = peer
                .get("TailscaleIPs")
                .and_then(Value::as_array)
                .and_then(|ips| {
                    ips.iter()
                        .filter_map(Value::as_str)
                        .find(|ip| ip.contains('.'))
                        .map(ToString::to_string)
                });
            let online = peer.get("Online").and_then(Value::as_bool).unwrap_or(false);
            same_user_peers.push(DiscoveredTailscalePeer {
                short_alias: derive_short_alias(&host_name),
                host_name,
                dns_name,
                ipv4,
                online,
            });
        }
    }
    same_user_peers.sort_by(|a, b| a.host_name.cmp(&b.host_name));

    Ok(TailscaleInspection {
        installed: true,
        backend_state,
        self_host_name,
        self_dns_name,
        self_ipv4,
        self_login_name,
        self_display_name,
        magic_dns_suffix,
        cert_domains,
        ssh_enabled: ssh_enabled_hint.unwrap_or(false),
        same_user_peers,
    })
}

pub fn check_tailscale_ssh_enabled(ts_bin: &Path) -> bool {
    let ts_str = ts_bin.to_string_lossy();
    if let Ok(prefs) = run_cmd(&ts_str, &["debug", "prefs"], &[], None)
        && let Ok(val) = serde_json::from_slice::<Value>(&prefs.stdout)
        && let Some(run_ssh) = val.get("RunSSH").and_then(Value::as_bool)
    {
        return run_ssh;
    }
    false
}

pub fn inspect_tailscale() -> Result<TailscaleInspection> {
    let Some(ts_bin) = find_in_path("tailscale", &[PathBuf::from("/usr/bin")]) else {
        return Ok(TailscaleInspection {
            installed: false,
            backend_state: "NotInstalled".into(),
            self_host_name: String::new(),
            self_dns_name: String::new(),
            self_ipv4: None,
            self_login_name: None,
            self_display_name: None,
            magic_dns_suffix: String::new(),
            cert_domains: Vec::new(),
            ssh_enabled: false,
            same_user_peers: Vec::new(),
        });
    };
    let out = run_cmd(&ts_bin.to_string_lossy(), &["status", "--json"], &[], None)?;
    let ssh_enabled = check_tailscale_ssh_enabled(&ts_bin);
    parse_tailscale_status_json(&out.stdout_str(), Some(ssh_enabled))
}

pub fn ensure_tailscale_ssh() -> Result<TailscaleInspection> {
    let Some(ts_bin) = find_in_path("tailscale", &[PathBuf::from("/usr/bin")]) else {
        return Err(SetupError::Config(
            "Tailscale is not installed on this host; install tailscale and run `tailscale up --ssh` first".into(),
        ));
    };
    let mut info = inspect_tailscale()?;
    if info.backend_state != "Running" {
        return Err(SetupError::Config(format!(
            "Tailscale daemon is in state `{}` (expected `Running`); sign in with `sudo tailscale up --ssh` first",
            info.backend_state
        )));
    }
    if !info.ssh_enabled {
        run_privileged(
            &ts_bin,
            &["set", "--ssh", "--accept-risk=lose-ssh"],
            "Enabling Tailscale SSH (`tailscale set --ssh`)",
        )?;
        info = inspect_tailscale()?;
    }
    Ok(info)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_status_and_discovers_same_user_desktop_peers() {
        let fixture = r#"{
          "BackendState": "Running",
          "MagicDNSSuffix": "taild36e05.ts.net",
          "CertDomains": ["wen-t10.taild36e05.ts.net"],
          "Self": {
            "HostName": "wen-t10",
            "DNSName": "wen-t10.taild36e05.ts.net.",
            "TailscaleIPs": ["100.68.73.90", "fd7a:115c:a1e0::1"],
            "UserID": 42,
            "OS": "linux"
          },
          "Peer": {
            "nodekey:1": {
              "HostName": "wen-mini",
              "DNSName": "wen-mini.taild36e05.ts.net.",
              "TailscaleIPs": ["100.78.81.1"],
              "UserID": 42,
              "OS": "linux",
              "Online": true
            },
            "nodekey:2": {
              "HostName": "pixel-phone",
              "DNSName": "pixel.taild36e05.ts.net.",
              "TailscaleIPs": ["100.90.1.2"],
              "UserID": 42,
              "OS": "android",
              "Online": true
            },
            "nodekey:3": {
              "HostName": "other-user-box",
              "DNSName": "other.taild36e05.ts.net.",
              "TailscaleIPs": ["100.90.1.3"],
              "UserID": 99,
              "OS": "linux",
              "Online": true
            }
          }
        }"#;
        let info = parse_tailscale_status_json(fixture, Some(true)).unwrap();
        assert_eq!(info.self_host_name, "wen-t10");
        assert_eq!(info.self_ipv4.as_deref(), Some("100.68.73.90"));
        assert_eq!(info.cert_domains, vec!["wen-t10.taild36e05.ts.net"]);
        assert!(info.ssh_enabled);
        assert_eq!(info.same_user_peers.len(), 1);
        assert_eq!(info.same_user_peers[0].host_name, "wen-mini");
        assert_eq!(info.same_user_peers[0].short_alias, "mini");
    }
}
