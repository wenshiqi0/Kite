//! End-to-end Kite Linux host self-bootstrap, GitHub Release pull & verification,
//! live Node handover, `kite-acp.service` management, and keyless Tailscale `peers.json` sync.

use crate::{
    Result, SetupError, atomic_write,
    deps::{ensure_bun, ensure_core, ensure_herdr},
    expand_tilde, extract_tar_gz, http_get_bytes, parse_sha256sums, random_hex, run_cmd,
    sha256_file,
    sunshine::{
        DEFAULT_SUNSHINE_PORT, HERDR_UNIT_NAME, SunshineReport, SunshineSetupOptions,
        finalize_sunshine_after_host_install, prepare_sunshine_before_host_install,
        render_herdr_unit,
    },
    tailscale::{TailscaleInspection, derive_short_alias, ensure_tailscale_ssh, inspect_tailscale},
    user_home, verify_sha256,
};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeSet,
    env, fs,
    net::{IpAddr, SocketAddr, TcpStream},
    path::{Path, PathBuf},
    time::Duration,
};

pub const DEFAULT_GITHUB_REPO: &str = "wenshiqi0/Kite";
pub const DEFAULT_ACP_PORT: u16 = 49940;

#[derive(Debug, Clone)]
pub struct HostSetupOptions {
    pub terminal_backend: String,
    pub repo: String,
    pub version: Option<String>,
    pub archive: Option<PathBuf>,
    pub sums_file: Option<PathBuf>,
    pub workspaces: Vec<PathBuf>,
    pub acp_port: u16,
    pub migrate_node: bool,
    pub skip_acp: bool,
    pub skip_sunshine: bool,
    pub setup_sunshine_input: bool,
    pub sunshine_port: u16,
    pub enable_tailscale_ssh: bool,
    pub self_install: bool,
    pub skill_dirs: Vec<String>,
}

impl Default for HostSetupOptions {
    fn default() -> Self {
        Self {
            terminal_backend: "auto".into(),
            repo: DEFAULT_GITHUB_REPO.to_string(),
            version: None,
            archive: None,
            sums_file: None,
            workspaces: Vec::new(),
            acp_port: DEFAULT_ACP_PORT,
            migrate_node: false,
            skip_acp: false,
            skip_sunshine: false,
            setup_sunshine_input: false,
            sunshine_port: DEFAULT_SUNSHINE_PORT,
            enable_tailscale_ssh: false,
            self_install: true,
            skill_dirs: vec![
                "~/.agents/skills".to_string(),
                "~/.claude/skills".to_string(),
            ],
        }
    }
}

#[derive(Debug, Serialize)]
pub struct HostSetupReport {
    pub version: String,
    pub bun_path: String,
    pub bun_version: String,
    pub bun_installed: bool,
    pub herdr_path: String,
    pub herdr_version: String,
    pub herdr_installed: bool,
    pub setup_binary: Option<String>,
    pub node_health: String,
    pub sunshine: Option<SunshineReport>,
    pub acp_unit: Option<String>,
    pub acp_mesh_url: Option<String>,
    pub peers_file: Option<String>,
    pub tailscale: TailscaleInspection,
}

fn github_token() -> Option<String> {
    env::var("GITHUB_TOKEN")
        .ok()
        .or_else(|| env::var("GH_TOKEN").ok())
        .filter(|s| !s.trim().is_empty())
}

fn fetch_release_archive(repo: &str, requested_version: Option<&str>) -> Result<(String, Vec<u8>)> {
    let token = github_token();
    let api_url = match requested_version {
        Some(ver) => {
            let tag = if ver.starts_with('v') {
                ver.to_string()
            } else {
                format!("v{ver}")
            };
            format!("https://api.github.com/repos/{repo}/releases/tags/{tag}")
        }
        None => format!("https://api.github.com/repos/{repo}/releases/latest"),
    };
    eprintln!("==> Querying GitHub Release metadata ({api_url})...");
    let meta_bytes = http_get_bytes(&api_url, token.as_deref())?;
    let meta: Value = serde_json::from_slice(&meta_bytes)?;
    let tag_name = meta
        .get("tag_name")
        .and_then(Value::as_str)
        .ok_or_else(|| SetupError::Http("GitHub release JSON missing tag_name".into()))?;
    let version = tag_name.strip_prefix('v').unwrap_or(tag_name).to_string();
    let expected_asset_name = format!("kite-host-{version}-linux-x86_64.tar.gz");

    let assets = meta
        .get("assets")
        .and_then(Value::as_array)
        .ok_or_else(|| SetupError::Http("GitHub release JSON missing assets array".into()))?;

    let find_asset_url = |name: &str| -> Option<String> {
        assets.iter().find_map(|item| {
            if item.get("name").and_then(Value::as_str) == Some(name) {
                item.get("browser_download_url")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
            } else {
                None
            }
        })
    };

    let sums_url = find_asset_url("SHA256SUMS")
        .ok_or_else(|| SetupError::Http(format!("Release {tag_name} has no SHA256SUMS asset")))?;
    let archive_url = find_asset_url(&expected_asset_name).ok_or_else(|| {
        SetupError::Http(format!(
            "Release {tag_name} has no `{expected_asset_name}` asset"
        ))
    })?;

    eprintln!("==> Downloading SHA256SUMS and {expected_asset_name}...");
    let sums_bytes = http_get_bytes(&sums_url, token.as_deref())?;
    let sums_map = parse_sha256sums(&String::from_utf8_lossy(&sums_bytes));
    let expected_hash = sums_map.get(&expected_asset_name).ok_or_else(|| {
        SetupError::Config(format!(
            "SHA256SUMS in {tag_name} does not list {expected_asset_name}"
        ))
    })?;

    let archive_bytes = http_get_bytes(&archive_url, token.as_deref())?;
    verify_sha256(&expected_asset_name, &archive_bytes, expected_hash)?;
    Ok((version, archive_bytes))
}

fn load_local_archive(archive: &Path, sums_file: Option<&Path>) -> Result<(String, Vec<u8>)> {
    let bytes = fs::read(archive)?;
    let file_name = archive
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| SetupError::Config("invalid archive file name".into()))?;
    if let Some(sums_path) = sums_file {
        let sums_text = fs::read_to_string(sums_path)?;
        let map = parse_sha256sums(&sums_text);
        let expected = map.get(file_name).ok_or_else(|| {
            SetupError::Config(format!(
                "{} does not contain an entry for {file_name}",
                sums_path.display()
            ))
        })?;
        verify_sha256(file_name, &bytes, expected)?;
    }
    let version = file_name
        .strip_prefix("kite-host-")
        .and_then(|s| s.strip_suffix("-linux-x86_64.tar.gz"))
        .unwrap_or("local")
        .to_string();
    Ok((version, bytes))
}

pub fn parse_existing_acp_workspaces(unit_text: &str) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for line in unit_text.lines() {
        let trimmed = line.trim();
        if let Some(exec) = trimmed.strip_prefix("ExecStart=") {
            let tokens: Vec<&str> = exec.split_whitespace().collect();
            let mut idx = 0;
            while idx < tokens.len() {
                if tokens[idx] == "--workspace"
                    && let Some(val) = tokens.get(idx + 1)
                {
                    let unquoted = val.trim_matches('"').trim_matches('\'');
                    if !unquoted.is_empty() {
                        out.push(PathBuf::from(unquoted));
                    }
                    idx += 2;
                    continue;
                }
                idx += 1;
            }
        }
    }
    out
}

pub fn render_acp_service_unit(home: &Path, workspaces: &[PathBuf], port: u16) -> String {
    let node_bin = home.join(".local/bin/kite-node");
    let mut ws_args = Vec::new();
    for ws in workspaces {
        ws_args.push(format!("--workspace {}", ws.display()));
    }
    let ws_joined = ws_args.join(" ");
    format!(
        "[Unit]\n\
Description=Kite authenticated network ACP\n\
After=kite-node.service\n\
\n\
[Service]\n\
EnvironmentFile=-%h/.config/kite/harness.env\n\
Type=simple\n\
ExecStart={} acp serve {} --port {}\n\
Restart=on-failure\n\
RestartSec=3\n\
TimeoutStopSec=10\n\
KillMode=mixed\n\
MemoryMax=1G\n\
TasksMax=256\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        node_bin.display(),
        ws_joined,
        port
    )
}

pub fn build_keyless_peers_json(
    home: &Path,
    acp_port: u16,
    ts: &TailscaleInspection,
    existing_json: Option<&str>,
) -> Result<(Value, Vec<String>)> {
    let mut peers = Map::new();
    let mut stale_token_files = Vec::new();
    let local_token_path = home
        .join(".config/kite/acp/token")
        .to_string_lossy()
        .into_owned();

    let self_alias = if !ts.self_host_name.is_empty() {
        derive_short_alias(&ts.self_host_name)
    } else {
        "local".to_string()
    };

    if let Some(raw) = existing_json
        && let Ok(parsed) = serde_json::from_str::<Value>(raw)
        && let Some(old_peers) = parsed.get("peers").and_then(Value::as_object)
    {
        for (alias, cfg) in old_peers {
            if alias == &self_alias {
                continue;
            }
            if let Some(ssh_target) = cfg.get("sshTarget").and_then(Value::as_str) {
                let host = ssh_target
                    .rsplit_once('@')
                    .map(|(_, h)| h)
                    .unwrap_or(ssh_target);
                if let Some(tf) = cfg.get("tokenFile").and_then(Value::as_str)
                    && tf != local_token_path
                {
                    stale_token_files.push(tf.to_string());
                }
                peers.insert(
                    alias.clone(),
                    json!({
                        "auth": "tailscale",
                        "host": host,
                    }),
                );
            } else {
                peers.insert(alias.clone(), cfg.clone());
            }
        }
    }

    peers.insert(
        self_alias.clone(),
        json!({
            "url": format!("ws://127.0.0.1:{acp_port}/acp"),
            "tokenFile": local_token_path,
        }),
    );

    for p in &ts.same_user_peers {
        if p.short_alias != self_alias && !peers.contains_key(&p.short_alias) {
            let acp_reachable = if existing_json.is_some() {
                // In unit tests or existing setups without live probes, only auto-add if no IPv4 or live ACP port responds.
                p.ipv4
                    .as_deref()
                    .and_then(|s| s.parse::<IpAddr>().ok())
                    .is_none_or(|ip| {
                        TcpStream::connect_timeout(
                            &SocketAddr::new(ip, acp_port),
                            Duration::from_millis(400),
                        )
                        .is_ok()
                    })
            } else {
                p.online
                    && p.ipv4
                        .as_deref()
                        .and_then(|s| s.parse::<IpAddr>().ok())
                        .is_some_and(|ip| {
                            TcpStream::connect_timeout(
                                &SocketAddr::new(ip, acp_port),
                                Duration::from_millis(400),
                            )
                            .is_ok()
                        })
            };
            if acp_reachable {
                peers.insert(
                    p.short_alias.clone(),
                    json!({
                        "auth": "tailscale",
                        "host": p.host_name,
                    }),
                );
            }
        }
    }

    Ok((json!({ "peers": peers }), stale_token_files))
}

fn self_install_setup_binary(home: &Path) -> Result<Option<PathBuf>> {
    let exe = env::current_exe()?;
    let dest = home.join(".local/bin/kite-setup");
    if dest.exists()
        && let (Ok(src_hash), Ok(dst_hash)) = (sha256_file(&exe), sha256_file(&dest))
        && src_hash == dst_hash
    {
        return Ok(Some(dest));
    }
    let bytes = fs::read(&exe)?;
    atomic_write(&dest, &bytes, 0o755)?;
    Ok(Some(dest))
}

pub fn setup_host(options: &HostSetupOptions) -> Result<HostSetupReport> {
    let home = user_home()?;
    let (bun_path, bun_version, bun_installed) = ensure_bun(&home, false)?;
    let saved = fs::read(home.join(".config/kite/node.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v["herdr"].as_str().map(PathBuf::from));
    let mode = match options.terminal_backend.as_str() {
        "auto" => match saved
            .as_deref()
            .and_then(Path::file_name)
            .and_then(|s| s.to_str())
        {
            Some("hc" | "herdr-core") => "hc",
            Some("none") => "none",
            _ => "herdr",
        },
        s @ ("herdr" | "hc" | "none") => s,
        _ => return Err(SetupError::Config("invalid terminal backend".into())),
    };
    let (herdr_path, herdr_version, herdr_installed) = match mode {
        "hc" if options.terminal_backend == "auto"
            && saved.as_ref().is_some_and(|p| p.is_file()) =>
        {
            (saved.unwrap(), "existing".into(), false)
        }
        "hc" => ensure_core(&home)?,
        "none" => (PathBuf::from("none"), "disabled".into(), false),
        _ => ensure_herdr(&home, false)?,
    };

    let setup_binary = if options.self_install {
        self_install_setup_binary(&home)?.map(|p| p.to_string_lossy().into_owned())
    } else {
        None
    };

    let prepared_sunshine = if options.skip_sunshine {
        let herdr_unit = home.join(".config/systemd/user").join(HERDR_UNIT_NAME);
        if mode == "herdr"
            && !herdr_unit.exists()
            && !Path::new("/etc/systemd/user")
                .join(HERDR_UNIT_NAME)
                .exists()
            && !Path::new("/usr/lib/systemd/user")
                .join(HERDR_UNIT_NAME)
                .exists()
        {
            atomic_write(
                &herdr_unit,
                render_herdr_unit(&herdr_path).as_bytes(),
                0o644,
            )?;
        }
        None
    } else {
        Some(prepare_sunshine_before_host_install(
            &home,
            &herdr_path,
            &SunshineSetupOptions {
                force_install: false,
                setup_input_rules: options.setup_sunshine_input,
                port: options.sunshine_port,
            },
        )?)
    };

    let (_hint_version, archive_bytes) = if let Some(ref archive) = options.archive {
        load_local_archive(archive, options.sums_file.as_deref())?
    } else {
        fetch_release_archive(&options.repo, options.version.as_deref())?
    };

    let staging = env::temp_dir().join(format!(
        "kite-setup-host-{}-{}",
        std::process::id(),
        random_hex(6)?
    ));
    fs::create_dir_all(&staging)?;
    let install_res = (|| -> Result<String> {
        extract_tar_gz(&archive_bytes, &staging, true)?;
        let manifest_path = staging.join("host-manifest.json");
        let manifest: Value = serde_json::from_slice(&fs::read(&manifest_path)?)?;
        let pkg_version = manifest
            .get("version")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_string();

        let install_js = staging.join("install.js");
        let install_js_str = install_js.to_string_lossy().into_owned();
        let mut args = vec![install_js_str.as_str(), "--enable"];
        let terminal_path = herdr_path.to_string_lossy();
        if options.terminal_backend != "auto" || mode != "herdr" {
            args.extend([
                "--terminal-backend",
                mode,
                "--terminal-path",
                terminal_path.as_ref(),
            ]);
        }
        if options.migrate_node {
            args.push("--migrate-node");
        }
        let expanded_skills: Vec<String> = options
            .skill_dirs
            .iter()
            .map(|d| expand_tilde(d, &home).to_string_lossy().into_owned())
            .collect();
        for dir in &expanded_skills {
            args.push("--skill-dir");
            args.push(dir.as_str());
        }

        let path_env = format!(
            "{}:{}:{}:{}",
            bun_path
                .parent()
                .unwrap_or(Path::new("/usr/local/bin"))
                .display(),
            home.join(".local/bin").display(),
            "/usr/local/bin:/usr/bin:/bin",
            env::var("PATH").unwrap_or_default()
        );
        let mut env_pairs: Vec<(&str, &str)> = vec![("PATH", path_env.as_str())];
        if let Some(ref prepared) = prepared_sunshine {
            for (k, v) in &prepared.detected_env {
                env_pairs.push((k.as_str(), v.as_str()));
            }
        }
        eprintln!("==> Running Kite Linux host installer (v{pkg_version})...");
        let _ = run_cmd(&bun_path.to_string_lossy(), &args, &env_pairs, None)?;
        Ok(pkg_version)
    })();
    let _ = fs::remove_dir_all(&staging);
    let installed_version = install_res?;

    // Reconcile node.json (`DISPLAY`, `XAUTHORITY`, Sunshine settings) and restart Sunshine
    // BEFORE asserting `kite status == ready`, so a brand-new host with no prior `node.json`
    // passes on its very first run.
    let sunshine = if let Some(ref prepared) = prepared_sunshine {
        Some(finalize_sunshine_after_host_install(
            &home,
            prepared,
            options.sunshine_port,
        )?)
    } else {
        None
    };

    let kite_bin = home.join(".local/bin/kite");
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    let (node_health, last_status_json) = loop {
        let status_out = run_cmd(
            &kite_bin.to_string_lossy(),
            &["status", "--refresh"],
            &[],
            None,
        )?;
        let status_json: Value = serde_json::from_slice(&status_out.stdout)?;
        let health = status_json
            .get("health")
            .and_then(Value::as_str)
            .unwrap_or("unknown")
            .to_string();
        if health == "ready" || std::time::Instant::now() >= deadline {
            break (health, status_json);
        }
        std::thread::sleep(Duration::from_millis(250));
    };
    if node_health != "ready" {
        let no_x11_display = sunshine
            .as_ref()
            .is_some_and(|s| s.detected_display.is_none());
        let only_sunshine_inactive = last_status_json
            .get("services")
            .and_then(Value::as_array)
            .is_some_and(|svcs| {
                !svcs.is_empty()
                    && svcs.iter().all(|svc| {
                        svc.get("active").and_then(Value::as_bool) == Some(true)
                            || svc.get("name").and_then(Value::as_str) == Some("Sunshine")
                    })
            });
        if no_x11_display && only_sunshine_inactive {
            return Err(SetupError::Config(
                "kite-node and Herdr are installed and active, but Sunshine could not start because no active X11 desktop session (`DISPLAY`) was detected; log in to your X11 desktop and re-run `kite-setup host`, or pass `--skip-sunshine` on a headless server".into(),
            ));
        }
        return Err(SetupError::Config(format!(
            "kite-node reported health `{node_health}` instead of `ready`"
        )));
    }

    let tailscale = if options.enable_tailscale_ssh {
        ensure_tailscale_ssh()?
    } else {
        inspect_tailscale()?
    };

    let (acp_unit, acp_mesh_url, peers_file) = if options.skip_acp {
        (None, None, None)
    } else {
        let unit_path = home.join(".config/systemd/user/kite-acp.service");
        let mut ws_set = BTreeSet::new();
        if !options.workspaces.is_empty() {
            for w in &options.workspaces {
                ws_set.insert(w.clone());
            }
        } else if let Ok(existing_unit) = fs::read_to_string(&unit_path) {
            for w in parse_existing_acp_workspaces(&existing_unit) {
                ws_set.insert(w);
            }
        }
        if ws_set.is_empty() {
            let default_ws = home.join("workspace");
            fs::create_dir_all(&default_ws)?;
            ws_set.insert(default_ws);
        }
        let workspaces: Vec<PathBuf> = ws_set.into_iter().collect();
        let unit_body = render_acp_service_unit(&home, &workspaces, options.acp_port);
        atomic_write(&unit_path, unit_body.as_bytes(), 0o644)?;

        run_cmd("systemctl", &["--user", "daemon-reload"], &[], None)?;
        run_cmd(
            "systemctl",
            &["--user", "enable", "kite-acp.service"],
            &[],
            None,
        )?;
        run_cmd(
            "systemctl",
            &["--user", "restart", "kite-acp.service"],
            &[],
            None,
        )?;

        let peers_path = home.join(".config/kite/acp/peers.json");
        let existing_peers = fs::read_to_string(&peers_path).ok();
        let (peers_val, stale_tokens) = build_keyless_peers_json(
            &home,
            options.acp_port,
            &tailscale,
            existing_peers.as_deref(),
        )?;
        let formatted = format!("{}\n", serde_json::to_string_pretty(&peers_val)?);
        atomic_write(&peers_path, formatted.as_bytes(), 0o600)?;
        for token_path in stale_tokens {
            let p = Path::new(&token_path);
            if p.starts_with(home.join(".config/kite/acp"))
                && p.file_name().is_some_and(|n| n != "token")
            {
                let _ = fs::remove_file(p);
            }
        }

        let mesh_url = tailscale
            .self_ipv4
            .as_ref()
            .map(|ip| format!("ws://{ip}:{}/acp", options.acp_port));
        (
            Some(unit_path.to_string_lossy().into_owned()),
            mesh_url,
            Some(peers_path.to_string_lossy().into_owned()),
        )
    };

    Ok(HostSetupReport {
        version: installed_version,
        bun_path: bun_path.to_string_lossy().into_owned(),
        bun_version,
        bun_installed,
        herdr_path: herdr_path.to_string_lossy().into_owned(),
        herdr_version,
        herdr_installed,
        setup_binary,
        node_health,
        sunshine,
        acp_unit,
        acp_mesh_url,
        peers_file,
        tailscale,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tailscale::DiscoveredTailscalePeer;

    #[test]
    fn parses_workspaces_and_upgrades_legacy_ssh_peers_to_keyless_tailscale() {
        let unit = "[Service]\nExecStart=/home/u/.local/bin/kite-node acp serve --workspace /home/u/workspace --workspace /home/u/Documents --port 49940\n";
        let ws = parse_existing_acp_workspaces(unit);
        assert_eq!(
            ws,
            vec![
                PathBuf::from("/home/u/workspace"),
                PathBuf::from("/home/u/Documents")
            ]
        );

        let ts = TailscaleInspection {
            installed: true,
            backend_state: "Running".into(),
            self_host_name: "wen-t10".into(),
            self_dns_name: "wen-t10.taild36e05.ts.net".into(),
            self_ipv4: Some("100.68.73.90".into()),
            self_login_name: Some("winskywenme@gmail.com".into()),
            self_display_name: Some("Win Winsky".into()),
            magic_dns_suffix: "taild36e05.ts.net".into(),
            cert_domains: vec!["wen-t10.taild36e05.ts.net".into()],
            ssh_enabled: true,
            same_user_peers: vec![DiscoveredTailscalePeer {
                host_name: "wen-h255".into(),
                short_alias: "h255".into(),
                dns_name: "wen-h255.taild36e05.ts.net".into(),
                ipv4: None,
                online: true,
            }],
        };
        let legacy = r#"{
          "peers": {
            "mini": {
              "url": "ws://127.0.0.1:49940/acp",
              "tokenFile": "/home/u/.config/kite/acp/mini.token",
              "sshTarget": "u@wen-mini"
            },
            "t10": {
              "url": "ws://127.0.0.1:49940/acp",
              "tokenFile": "/home/u/.config/kite/acp/token"
            }
          }
        }"#;
        let (built, stale) =
            build_keyless_peers_json(Path::new("/home/u"), 49940, &ts, Some(legacy)).unwrap();
        assert_eq!(stale, vec!["/home/u/.config/kite/acp/mini.token"]);
        assert_eq!(built["peers"]["mini"]["auth"], "tailscale");
        assert_eq!(built["peers"]["mini"]["host"], "wen-mini");
        assert_eq!(built["peers"]["h255"]["auth"], "tailscale");
        assert_eq!(built["peers"]["h255"]["host"], "wen-h255");
        assert_eq!(built["peers"]["t10"]["url"], "ws://127.0.0.1:49940/acp");
    }
}
