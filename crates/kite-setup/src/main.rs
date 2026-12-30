use kite_setup::{
    Result, SetupError, current_username, expand_tilde,
    host::{DEFAULT_ACP_PORT, DEFAULT_GITHUB_REPO, HostSetupOptions, setup_host},
    outline::{
        AutoDreamInstallOptions, AutoDreamRunOptions, AutoDreamRunner, AutoDreamWritePolicy,
        DEFAULT_OUTLINE_PORT, DEFAULT_STALE_STATE_DAYS, DEFAULT_STALE_VERIFIED_DAYS, DreamOptions,
        ImportKnowledgeOptions, OutlineDeployOptions, SyncIndexOptions, configure_mcp,
        create_api_key_from_container, deploy_outline, import_knowledge, inspect_auto_dream_status,
        install_auto_dream, root_bootstrap, run_auto_dream, run_dream, run_mcp_stdio_with_paths,
        sync_index, uninstall_auto_dream,
    },
    push::{PushConfigureOptions, configure_push, inspect_push},
    sunshine::{
        DEFAULT_SUNSHINE_PORT, SunshineSetupOptions, root_bootstrap_sunshine,
        setup_sunshine_standalone,
    },
    tailscale::inspect_tailscale,
    user_home,
    workspaces::{add_workspace, inspect_workspaces, remove_workspace},
};
use std::{env, io::Read, path::PathBuf, process};

const USAGE: &str = "\
Kite Host & Outline Stack Bootstrap CLI (`kite-setup`)

USAGE:
  kite-setup status
      Inspect local Tailscale identity, HTTPS CertDomains, and peer discovery.

  kite-setup host [OPTIONS]
      Self-bootstrap or live-upgrade a Linux Kite host node + Sunshine + keyless ACP:
        --repo <OWNER/REPO>        GitHub repository (default: wenshiqi0/Kite)
        --version <X.Y.Z>          Specific release version (default: latest release)
        --archive <PATH>           Install from a pre-downloaded kite-host-*.tar.gz
        --sums-file <PATH>         Verify --archive against a SHA256SUMS file
        --workspace <DIR>          Allowed workspace for kite-acp.service (repeatable)
        --acp-port <PORT>          ACP gateway port (default: 49940)
        --sunshine-port <PORT>     Sunshine base port (default: 47989)
        --setup-sunshine-input     Install /dev/uinput & /dev/uhid udev rules + render/input groups
        --terminal-backend <MODE>  auto (Core by default), hc or none
        --skip-sunshine            Skip Sunshine remote-desktop host setup
        --migrate-node             Stop pre-liveUpgrade node during one-time migration
        --skip-acp                 Skip provisioning/restarting kite-acp.service
        --enable-tailscale-ssh     Enable `tailscale set --ssh` if not yet enabled
        --no-self-install          Do not copy kite-setup to ~/.local/bin/kite-setup

  kite-setup sunshine [setup | status | root-bootstrap] [OPTIONS]
      Bootstrap, reconcile, or inspect Sunshine remote-desktop streaming & auto-PIN pairing:
        setup [--port <PORT>] [--with-input-rules] [--force-install]
        root-bootstrap [--user <USER>] [--install-deb]

  kite-setup push [status | configure] [OPTIONS]
      Inspect or configure host push notifications (zero-GMS ntfy/UnifiedPush & FCM):
        status [--config <PATH>] [--node-config <PATH>] [--state-dir <PATH>]
        configure [--config <PATH>] [--node-config <PATH>] [--state-dir <PATH>]
                  [--enable-self-hosted | --disable-self-hosted]
                  [--privacy-mode <generic|labels>]
                  [--host-label <LABEL> | --clear-host-label]
                  [--bearer-token-stdin | --bearer-token-file <PATH> | --clear-bearer-token]
                  [--fcm-service-account <PATH> | --clear-fcm-service-account]

  kite-setup workspaces [status | add <DIR> | remove <DIR>] [OPTIONS]
      Manage allowed workspace roots in ~/.config/kite/workspaces.json (0600) for Git worktrees:
        status [--config <PATH>] [--acp-unit <PATH>]
        add <DIR> [--config <PATH>] [--acp-unit <PATH>]
        remove <DIR> [--config <PATH>] [--acp-unit <PATH>]

  kite-setup proactive [status | tick [--dry-run] | sync | close <NUMBER> | install | uninstall] [--state-dir <PATH>]
  kite-setup proactive today [--preview | --reviewed] [--state-dir <PATH>]
  kite-setup proactive carry --reviewed <PRIVATE_CHECKLIST> [--state-dir <PATH>]
  kite-setup proactive approve <TASK> <COMMIT> | reject <TASK> [--state-dir <PATH>]
      Inspect and advance the opt-in Auto-Dream schedule. Configure ~/.config/kite/proactive.json
      (0600). Install enables the independent user timer. Approval pins the prepared revision.

  kite-setup outline deploy [OPTIONS]
      Install Docker + Tailscale HTTPS reverse proxy (if needed), generate .env &
      compose.yaml, pull & start PostgreSQL + Redis + Outline, and verify health:
        --dir <PATH>               Deployment directory (default: ~/.local/share/kite/outline)
        --url <HTTPS_URL>          Public Tailscale HTTPS URL (auto-detected from CertDomains)
        --port <PORT>              Local loopback port for Outline (default: 3030)
        --google-client-id <ID>    Google OAuth 2.0 Web Client ID
        --google-client-secret <S> Google OAuth 2.0 Web Client Secret
        --admin-email <EMAIL>      Initial Admin email (default: Tailscale login email)
        --team-name <NAME>         Initial Outline workspace name (default: Shared Knowledge)
        --skip-root                Skip privileged Docker / tailscale serve bootstrap

  kite-setup outline root-bootstrap [--user <USER>] [--upstream-port <PORT>]
      Idempotently install official Docker Engine + Compose & configure `tailscale serve`.

  kite-setup outline import-knowledge [OPTIONS]
      Idempotently import Markdown shared-knowledge entries into Outline:
        --entries-dir <PATH>       Directory containing *.md entries
        --url <HTTPS_URL>          Outline base URL (or OUTLINE_URL env)
        --api-key <KEY>            Outline API key (or OUTLINE_API_KEY env)
        --dry-run                  Validate and summarize entries without network writes

  kite-setup outline create-api-key [--dir <PATH>] [--name <NAME>] [--configure-mcp]
      Mint an Outline API key for the initialized admin user and optionally wire MCP.

  kite-setup outline configure-mcp [--url <HTTPS_URL>] [--api-key <KEY>] [--mcp-config <PATH>]
      Save private ~/.config/kite/outline.json (0600) and wire `knowledge` MCP server.

  kite-setup outline mcp [--config <PATH>] [--cache <PATH>] [--idempotency <PATH>]
      Run the stdio JSON-RPC `knowledge` MCP v2 server
      (`list_index`, `search`, `read`, `submit`, `deprecate`) with local CJK hybrid index.

  kite-setup outline sync-index [--config <PATH>] [--cache <PATH>]
      Refresh the local CJK/Latin hybrid search index cache from Outline.

  kite-setup outline dream [OPTIONS]
      Audit shared memory for drafts, legacy metadata, broken code_refs, staleness,
      and duplicate clusters; optionally sync Outline index docs or emit a Dream prompt:
        --config <PATH>            Outline MCP config path (default: ~/.config/kite/outline.json)
        --cache <PATH>             Local index cache path (default: ~/.cache/kite/knowledge-index.json)
        --project <NAME>           Restrict audit/index sync to one project
        --repo <PATH>              Repository root to verify `code_refs` paths (repeatable)
        --stale-state-days <N>     Age threshold for `project_state` entries (default: 30)
        --stale-verified-days <N>  Age threshold for `verified` entries (default: 90)
        --apply                    Apply safe deterministic maintenance actions
        --sync-index-doc           With --apply, publish/update per-project `[INDEX]` docs in Outline
        --emit-prompt              Include a bounded Dream consolidation prompt in JSON output
        --prompt-out <PATH>        Write the Dream consolidation prompt Markdown to a file

  kite-setup outline auto-dream [install | run | status | uninstall] [OPTIONS]
      Multi-host Auto-Dream on the Outline host: harvest incremental sessions from peer hosts
      (Antigravity, Codex, Claude Code) + local host, run headless consolidation, sync `[INDEX]`:
        install [--peer <acp:ALIAS|USER@HOST>] [--no-local] [--interval-hours <N>] [--min-sessions <N>]
                [--max-sessions <N>] [--lookback-hours <N>]
                [--write-policy <hybrid|draft-only|auto-verified>]
                [--runner <antigravity|codex>] [--model <MODEL>] [--effort <EFFORT>]
                [--timeout-secs <N>] [--repo <PATH>] [--config <PATH>] [--state-dir <PATH>]
                [--no-systemd]
        run     [--config <PATH>] [--outline-config <PATH>] [--cache <PATH>] [--state-dir <PATH>]
                [--peer <acp:ALIAS|USER@HOST>] [--no-local] [--lookback-hours <N>] [--max-sessions <N>]
                [--write-policy <hybrid|draft-only|auto-verified>]
                [--runner <antigravity|codex>] [--model <MODEL>] [--effort <EFFORT>]
                [--dry-run] [--force] [--harvest-only] [--prompt-out <PATH>]
        status  [--config <PATH>] [--state-dir <PATH>]
        uninstall
";

fn take_val(args: &[String], idx: &mut usize, flag: &str) -> Result<String> {
    *idx += 1;
    args.get(*idx)
        .cloned()
        .ok_or_else(|| SetupError::Config(format!("missing value for `{flag}`")))
}

fn run_cli(args: Vec<String>) -> Result<()> {
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print!("{USAGE}");
        return Ok(());
    }

    match args[0].as_str() {
        "status" => {
            let ts = inspect_tailscale()?;
            println!("{}", serde_json::to_string_pretty(&ts)?);
            Ok(())
        }
        "host" => {
            let home = user_home()?;
            let mut opts = HostSetupOptions {
                repo: DEFAULT_GITHUB_REPO.to_string(),
                acp_port: DEFAULT_ACP_PORT,
                ..HostSetupOptions::default()
            };
            let mut i = 1usize;
            while i < args.len() {
                match args[i].as_str() {
                    "-h" | "--help" => {
                        print!("{USAGE}");
                        return Ok(());
                    }
                    "--repo" => opts.repo = take_val(&args, &mut i, "--repo")?,
                    "--version" => opts.version = Some(take_val(&args, &mut i, "--version")?),
                    "--archive" => {
                        let v = take_val(&args, &mut i, "--archive")?;
                        opts.archive = Some(expand_tilde(&v, &home));
                    }
                    "--sums-file" => {
                        let v = take_val(&args, &mut i, "--sums-file")?;
                        opts.sums_file = Some(expand_tilde(&v, &home));
                    }
                    "--workspace" => {
                        let v = take_val(&args, &mut i, "--workspace")?;
                        opts.workspaces.push(expand_tilde(&v, &home));
                    }
                    "--acp-port" => {
                        opts.acp_port = take_val(&args, &mut i, "--acp-port")?
                            .parse()
                            .map_err(|_| SetupError::Config("invalid --acp-port".into()))?;
                    }
                    "--sunshine-port" => {
                        opts.sunshine_port = take_val(&args, &mut i, "--sunshine-port")?
                            .parse()
                            .map_err(|_| SetupError::Config("invalid --sunshine-port".into()))?;
                    }
                    "--setup-sunshine-input" => opts.setup_sunshine_input = true,
                    "--terminal-backend" => {
                        opts.terminal_backend = take_val(&args, &mut i, "--terminal-backend")?
                    }
                    "--skip-sunshine" => opts.skip_sunshine = true,
                    "--migrate-node" => opts.migrate_node = true,
                    "--skip-acp" => opts.skip_acp = true,
                    "--enable-tailscale-ssh" => opts.enable_tailscale_ssh = true,
                    "--no-self-install" => opts.self_install = false,
                    other => {
                        return Err(SetupError::Config(format!(
                            "unknown `kite-setup host` option: `{other}`"
                        )));
                    }
                }
                i += 1;
            }
            let report = setup_host(&opts)?;
            println!("{}", serde_json::to_string_pretty(&report)?);
            Ok(())
        }
        "sunshine" => {
            let sub = args.get(1).map(String::as_str).unwrap_or("setup");
            match sub {
                "-h" | "--help" | "help" => {
                    print!("{USAGE}");
                    Ok(())
                }
                "root-bootstrap" => {
                    let mut user = current_username();
                    let mut install_deb = false;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--user" => user = take_val(&args, &mut i, "--user")?,
                            "--install-deb" => install_deb = true,
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `sunshine root-bootstrap` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = root_bootstrap_sunshine(&user, install_deb)?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "setup" | "status" => {
                    let mut opts = SunshineSetupOptions {
                        force_install: false,
                        setup_input_rules: false,
                        port: DEFAULT_SUNSHINE_PORT,
                    };
                    let mut i =
                        if matches!(args.get(1).map(String::as_str), Some("setup" | "status")) {
                            2usize
                        } else {
                            1usize
                        };
                    while i < args.len() {
                        match args[i].as_str() {
                            "--port" => {
                                opts.port = take_val(&args, &mut i, "--port")?
                                    .parse()
                                    .map_err(|_| SetupError::Config("invalid --port".into()))?;
                            }
                            "--with-input-rules" | "--setup-input-rules" => {
                                opts.setup_input_rules = true;
                            }
                            "--force-install" => opts.force_install = true,
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `kite-setup sunshine` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = setup_sunshine_standalone(&opts)?;
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                other => Err(SetupError::Config(format!(
                    "unknown `kite-setup sunshine` subcommand: `{other}`"
                ))),
            }
        }
        "push" => {
            let home = user_home()?;
            let sub = args.get(1).map(String::as_str).unwrap_or("status");
            match sub {
                "-h" | "--help" | "help" => {
                    print!("{USAGE}");
                    Ok(())
                }
                "status" => {
                    let mut config: Option<PathBuf> = None;
                    let mut node_config: Option<PathBuf> = None;
                    let mut state_dir: Option<PathBuf> = None;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                config = Some(expand_tilde(&v, &home));
                            }
                            "--node-config" => {
                                let v = take_val(&args, &mut i, "--node-config")?;
                                node_config = Some(expand_tilde(&v, &home));
                            }
                            "--state-dir" => {
                                let v = take_val(&args, &mut i, "--state-dir")?;
                                state_dir = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `kite-setup push status` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = inspect_push(
                        config.as_deref(),
                        node_config.as_deref(),
                        state_dir.as_deref(),
                    )?;
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                "configure" => {
                    let mut opts = PushConfigureOptions::default();
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                opts.config_path = Some(expand_tilde(&v, &home));
                            }
                            "--node-config" => {
                                let v = take_val(&args, &mut i, "--node-config")?;
                                opts.node_config_path = Some(expand_tilde(&v, &home));
                            }
                            "--state-dir" => {
                                let v = take_val(&args, &mut i, "--state-dir")?;
                                opts.state_dir = Some(expand_tilde(&v, &home));
                            }
                            "--enable-self-hosted" => opts.allow_self_hosted = Some(true),
                            "--disable-self-hosted" => opts.allow_self_hosted = Some(false),
                            "--privacy-mode" => {
                                opts.privacy_mode =
                                    Some(take_val(&args, &mut i, "--privacy-mode")?);
                            }
                            "--host-label" => {
                                opts.host_label =
                                    Some(Some(take_val(&args, &mut i, "--host-label")?));
                            }
                            "--clear-host-label" => opts.host_label = Some(None),
                            "--bearer-token-stdin" => {
                                let mut raw = String::new();
                                std::io::stdin().take(4097).read_to_string(&mut raw)?;
                                opts.bearer_token = Some(Some(raw.trim().to_string()));
                            }
                            "--bearer-token-file" => {
                                let v = take_val(&args, &mut i, "--bearer-token-file")?;
                                let p = expand_tilde(&v, &home);
                                let raw = std::fs::read_to_string(&p)?;
                                opts.bearer_token = Some(Some(raw.trim().to_string()));
                            }
                            "--clear-bearer-token" => opts.bearer_token = Some(None),
                            "--fcm-service-account" => {
                                let v = take_val(&args, &mut i, "--fcm-service-account")?;
                                opts.fcm_service_account = Some(Some(expand_tilde(&v, &home)));
                            }
                            "--clear-fcm-service-account" => {
                                opts.fcm_service_account = Some(None);
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `kite-setup push configure` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = configure_push(&opts)?;
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                other => Err(SetupError::Config(format!(
                    "unknown `kite-setup push` subcommand: `{other}`"
                ))),
            }
        }
        "workspaces" => {
            let home = user_home()?;
            let sub = args.get(1).map(String::as_str).unwrap_or("status");
            match sub {
                "-h" | "--help" | "help" => {
                    print!("{USAGE}");
                    Ok(())
                }
                "status" => {
                    let mut config: Option<PathBuf> = None;
                    let mut acp_unit: Option<PathBuf> = None;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                config = Some(expand_tilde(&v, &home));
                            }
                            "--acp-unit" => {
                                let v = take_val(&args, &mut i, "--acp-unit")?;
                                acp_unit = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `kite-setup workspaces status` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = inspect_workspaces(config.as_deref(), acp_unit.as_deref())?;
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                "add" | "remove" => {
                    let dir_arg = args.get(2).ok_or_else(|| {
                        SetupError::Config(format!(
                            "`kite-setup workspaces {sub}` requires a <DIR> argument"
                        ))
                    })?;
                    if dir_arg.starts_with('-') {
                        return Err(SetupError::Config(format!(
                            "`kite-setup workspaces {sub}` requires a <DIR> argument"
                        )));
                    }
                    let dir = expand_tilde(dir_arg, &home);
                    let mut config: Option<PathBuf> = None;
                    let mut acp_unit: Option<PathBuf> = None;
                    let mut i = 3usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                config = Some(expand_tilde(&v, &home));
                            }
                            "--acp-unit" => {
                                let v = take_val(&args, &mut i, "--acp-unit")?;
                                acp_unit = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `kite-setup workspaces {sub}` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = if sub == "add" {
                        add_workspace(&dir, config.as_deref(), acp_unit.as_deref())?
                    } else {
                        remove_workspace(&dir, config.as_deref(), acp_unit.as_deref())?
                    };
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                other => Err(SetupError::Config(format!(
                    "unknown `kite-setup workspaces` subcommand: `{other}`"
                ))),
            }
        }
        "proactive" => {
            let report = kite_setup::proactive::cli(&args[1..])?;
            println!("{}", serde_json::to_string_pretty(&report)?);
            Ok(())
        }
        "outline" => {
            let sub = args.get(1).map(String::as_str).unwrap_or("--help");
            match sub {
                "-h" | "--help" | "help" => {
                    print!("{USAGE}");
                    Ok(())
                }
                "root-bootstrap" => {
                    let mut user = current_username();
                    let mut port = DEFAULT_OUTLINE_PORT;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--user" => user = take_val(&args, &mut i, "--user")?,
                            "--upstream-port" => {
                                port = take_val(&args, &mut i, "--upstream-port")?
                                    .parse()
                                    .map_err(|_| {
                                        SetupError::Config("invalid --upstream-port".into())
                                    })?;
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline root-bootstrap` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = root_bootstrap(&user, port)?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "deploy" | "up" => {
                    let home = user_home()?;
                    let mut opts = OutlineDeployOptions {
                        dir: home.join(".local/share/kite/outline"),
                        url: None,
                        port: DEFAULT_OUTLINE_PORT,
                        google_client_id: None,
                        google_client_secret: None,
                        admin_email: None,
                        team_name: String::from("Shared Knowledge"),
                        skip_root: false,
                    };
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--dir" => {
                                let v = take_val(&args, &mut i, "--dir")?;
                                opts.dir = expand_tilde(&v, &home);
                            }
                            "--url" => opts.url = Some(take_val(&args, &mut i, "--url")?),
                            "--port" => {
                                opts.port = take_val(&args, &mut i, "--port")?
                                    .parse()
                                    .map_err(|_| SetupError::Config("invalid --port".into()))?;
                            }
                            "--google-client-id" => {
                                opts.google_client_id =
                                    Some(take_val(&args, &mut i, "--google-client-id")?);
                            }
                            "--google-client-secret" => {
                                opts.google_client_secret =
                                    Some(take_val(&args, &mut i, "--google-client-secret")?);
                            }
                            "--admin-email" => {
                                opts.admin_email = Some(take_val(&args, &mut i, "--admin-email")?);
                            }
                            "--team-name" => {
                                opts.team_name = take_val(&args, &mut i, "--team-name")?;
                            }
                            "--skip-root" => opts.skip_root = true,
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline deploy` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let report = deploy_outline(&opts)?;
                    println!("{}", serde_json::to_string_pretty(&report)?);
                    Ok(())
                }
                "import-knowledge" => {
                    let home = user_home()?;
                    let mut entries_dir = home.join("workspace/one2x/knowledge/entries");
                    let mut url = env::var("OUTLINE_URL").unwrap_or_default();
                    let mut api_key = env::var("OUTLINE_API_KEY").unwrap_or_default();
                    let mut dry_run = false;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--entries-dir" => {
                                let v = take_val(&args, &mut i, "--entries-dir")?;
                                entries_dir = expand_tilde(&v, &home);
                            }
                            "--url" => url = take_val(&args, &mut i, "--url")?,
                            "--api-key" | "--token" => {
                                api_key = take_val(&args, &mut i, "--api-key")?;
                            }
                            "--dry-run" => dry_run = true,
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline import-knowledge` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    if url.is_empty()
                        && !dry_run
                        && !home.join(".config/kite/outline.json").is_file()
                    {
                        let ts = inspect_tailscale()?;
                        if let Some(domain) = ts.cert_domains.first() {
                            url = format!("https://{domain}");
                        }
                    }
                    let res = import_knowledge(&ImportKnowledgeOptions {
                        entries_dir,
                        url,
                        api_key,
                        dry_run,
                    })?;
                    println!("{}", serde_json::to_string_pretty(&res)?);
                    Ok(())
                }
                "create-api-key" => {
                    let home = user_home()?;
                    let mut dir = home.join(".local/share/kite/outline");
                    let mut name = String::from("kite-knowledge-mcp");
                    let mut auto_mcp = false;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--dir" => {
                                let v = take_val(&args, &mut i, "--dir")?;
                                dir = expand_tilde(&v, &home);
                            }
                            "--name" => name = take_val(&args, &mut i, "--name")?,
                            "--configure-mcp" => auto_mcp = true,
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline create-api-key` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = create_api_key_from_container(&dir, &name, auto_mcp)?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "configure-mcp" => {
                    let home = user_home()?;
                    let mut url = env::var("OUTLINE_URL").unwrap_or_default();
                    let mut api_key = env::var("OUTLINE_API_KEY").unwrap_or_default();
                    let mut mcp_cfg: Option<PathBuf> = None;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--url" => url = take_val(&args, &mut i, "--url")?,
                            "--api-key" => api_key = take_val(&args, &mut i, "--api-key")?,
                            "--mcp-config" => {
                                let v = take_val(&args, &mut i, "--mcp-config")?;
                                mcp_cfg = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline configure-mcp` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = configure_mcp(&url, &api_key, mcp_cfg.as_deref())?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "mcp" => {
                    let home = user_home()?;
                    let mut cfg: Option<PathBuf> = None;
                    let mut cache: Option<PathBuf> = None;
                    let mut idempotency: Option<PathBuf> = None;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                cfg = Some(expand_tilde(&v, &home));
                            }
                            "--cache" => {
                                let v = take_val(&args, &mut i, "--cache")?;
                                cache = Some(expand_tilde(&v, &home));
                            }
                            "--idempotency" => {
                                let v = take_val(&args, &mut i, "--idempotency")?;
                                idempotency = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline mcp` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    run_mcp_stdio_with_paths(
                        cfg.as_deref(),
                        cache.as_deref(),
                        idempotency.as_deref(),
                    )
                }
                "sync-index" => {
                    let home = user_home()?;
                    let mut cfg: Option<PathBuf> = None;
                    let mut cache: Option<PathBuf> = None;
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                cfg = Some(expand_tilde(&v, &home));
                            }
                            "--cache" => {
                                let v = take_val(&args, &mut i, "--cache")?;
                                cache = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline sync-index` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = sync_index(&SyncIndexOptions {
                        config_override: cfg,
                        cache_path: cache,
                    })?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "dream" => {
                    let home = user_home()?;
                    let mut opts = DreamOptions {
                        config_override: None,
                        cache_path: None,
                        project: None,
                        repos: Vec::new(),
                        stale_state_days: DEFAULT_STALE_STATE_DAYS,
                        stale_verified_days: DEFAULT_STALE_VERIFIED_DAYS,
                        apply: false,
                        sync_index_doc: false,
                        emit_prompt: false,
                        prompt_out: None,
                    };
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                opts.config_override = Some(expand_tilde(&v, &home));
                            }
                            "--cache" => {
                                let v = take_val(&args, &mut i, "--cache")?;
                                opts.cache_path = Some(expand_tilde(&v, &home));
                            }
                            "--project" => {
                                opts.project = Some(take_val(&args, &mut i, "--project")?);
                            }
                            "--repo" => {
                                let v = take_val(&args, &mut i, "--repo")?;
                                opts.repos.push(expand_tilde(&v, &home));
                            }
                            "--stale-state-days" => {
                                opts.stale_state_days =
                                    take_val(&args, &mut i, "--stale-state-days")?
                                        .parse()
                                        .map_err(|_| {
                                            SetupError::Config("invalid --stale-state-days".into())
                                        })?;
                            }
                            "--stale-verified-days" => {
                                opts.stale_verified_days =
                                    take_val(&args, &mut i, "--stale-verified-days")?
                                        .parse()
                                        .map_err(|_| {
                                            SetupError::Config(
                                                "invalid --stale-verified-days".into(),
                                            )
                                        })?;
                            }
                            "--apply" => opts.apply = true,
                            "--sync-index-doc" => opts.sync_index_doc = true,
                            "--emit-prompt" => opts.emit_prompt = true,
                            "--prompt-out" => {
                                let v = take_val(&args, &mut i, "--prompt-out")?;
                                opts.prompt_out = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline dream` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    let out = run_dream(&opts)?;
                    println!("{}", serde_json::to_string_pretty(&out)?);
                    Ok(())
                }
                "auto-dream" => {
                    let home = user_home()?;
                    let sub = args.get(2).map(String::as_str).unwrap_or("status");
                    match sub {
                        "-h" | "--help" | "help" => {
                            print!("{USAGE}");
                            Ok(())
                        }
                        "install" => {
                            let mut opts = AutoDreamInstallOptions::default();
                            let mut i = 3usize;
                            while i < args.len() {
                                match args[i].as_str() {
                                    "--config" => {
                                        let v = take_val(&args, &mut i, "--config")?;
                                        opts.config_path = Some(expand_tilde(&v, &home));
                                    }
                                    "--state-dir" => {
                                        let v = take_val(&args, &mut i, "--state-dir")?;
                                        opts.state_dir = Some(expand_tilde(&v, &home));
                                    }
                                    "--peer" => {
                                        opts.peers.push(take_val(&args, &mut i, "--peer")?);
                                    }
                                    "--no-local" => opts.include_local = false,
                                    "--interval-hours" => {
                                        opts.interval_hours = Some(
                                            take_val(&args, &mut i, "--interval-hours")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --interval-hours".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--min-sessions" => {
                                        opts.min_sessions = Some(
                                            take_val(&args, &mut i, "--min-sessions")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --min-sessions".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--max-sessions" => {
                                        opts.max_sessions_per_run = Some(
                                            take_val(&args, &mut i, "--max-sessions")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --max-sessions".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--lookback-hours" => {
                                        opts.lookback_hours = Some(
                                            take_val(&args, &mut i, "--lookback-hours")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --lookback-hours".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--write-policy" => {
                                        let v = take_val(&args, &mut i, "--write-policy")?;
                                        opts.write_policy = Some(AutoDreamWritePolicy::parse(&v)?);
                                    }
                                    "--runner" => {
                                        let v = take_val(&args, &mut i, "--runner")?;
                                        opts.runner = Some(AutoDreamRunner::parse(&v)?);
                                    }
                                    "--model" => {
                                        opts.model = Some(take_val(&args, &mut i, "--model")?);
                                    }
                                    "--effort" => {
                                        opts.effort = Some(take_val(&args, &mut i, "--effort")?);
                                    }
                                    "--timeout-secs" => {
                                        opts.timeout_secs = Some(
                                            take_val(&args, &mut i, "--timeout-secs")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --timeout-secs".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--repo" => {
                                        let v = take_val(&args, &mut i, "--repo")?;
                                        opts.repos.push(expand_tilde(&v, &home));
                                    }
                                    "--no-systemd" => opts.no_systemd = true,
                                    other => {
                                        return Err(SetupError::Config(format!(
                                            "unknown `outline auto-dream install` option: `{other}`"
                                        )));
                                    }
                                }
                                i += 1;
                            }
                            let report = install_auto_dream(&opts)?;
                            println!("{}", serde_json::to_string_pretty(&report)?);
                            Ok(())
                        }
                        "run" => {
                            let mut opts = AutoDreamRunOptions::default();
                            let mut i = 3usize;
                            while i < args.len() {
                                match args[i].as_str() {
                                    "--config" => {
                                        let v = take_val(&args, &mut i, "--config")?;
                                        opts.config_path = Some(expand_tilde(&v, &home));
                                    }
                                    "--outline-config" => {
                                        let v = take_val(&args, &mut i, "--outline-config")?;
                                        opts.outline_config = Some(expand_tilde(&v, &home));
                                    }
                                    "--cache" => {
                                        let v = take_val(&args, &mut i, "--cache")?;
                                        opts.cache_path = Some(expand_tilde(&v, &home));
                                    }
                                    "--state-dir" => {
                                        let v = take_val(&args, &mut i, "--state-dir")?;
                                        opts.state_dir = Some(expand_tilde(&v, &home));
                                    }
                                    "--peer" => {
                                        opts.peers_override
                                            .push(take_val(&args, &mut i, "--peer")?);
                                    }
                                    "--no-local" => opts.include_local_override = Some(false),
                                    "--lookback-hours" => {
                                        opts.lookback_hours_override = Some(
                                            take_val(&args, &mut i, "--lookback-hours")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --lookback-hours".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--max-sessions" => {
                                        opts.max_sessions_override = Some(
                                            take_val(&args, &mut i, "--max-sessions")?
                                                .parse()
                                                .map_err(|_| {
                                                    SetupError::Config(
                                                        "invalid --max-sessions".into(),
                                                    )
                                                })?,
                                        );
                                    }
                                    "--write-policy" => {
                                        let v = take_val(&args, &mut i, "--write-policy")?;
                                        opts.write_policy_override =
                                            Some(AutoDreamWritePolicy::parse(&v)?);
                                    }
                                    "--runner" => {
                                        let v = take_val(&args, &mut i, "--runner")?;
                                        opts.runner_override = Some(AutoDreamRunner::parse(&v)?);
                                    }
                                    "--model" => {
                                        opts.model_override =
                                            Some(take_val(&args, &mut i, "--model")?);
                                    }
                                    "--effort" => {
                                        opts.effort_override =
                                            Some(take_val(&args, &mut i, "--effort")?);
                                    }
                                    "--dry-run" => opts.dry_run = true,
                                    "--force" => opts.force = true,
                                    "--harvest-only" => opts.harvest_only = true,
                                    "--prompt-out" => {
                                        let v = take_val(&args, &mut i, "--prompt-out")?;
                                        opts.prompt_out = Some(expand_tilde(&v, &home));
                                    }
                                    other => {
                                        return Err(SetupError::Config(format!(
                                            "unknown `outline auto-dream run` option: `{other}`"
                                        )));
                                    }
                                }
                                i += 1;
                            }
                            let report = run_auto_dream(&opts)?;
                            println!("{}", serde_json::to_string_pretty(&report)?);
                            Ok(())
                        }
                        "status" => {
                            let mut config: Option<PathBuf> = None;
                            let mut state_dir: Option<PathBuf> = None;
                            let mut i = 3usize;
                            while i < args.len() {
                                match args[i].as_str() {
                                    "--config" => {
                                        let v = take_val(&args, &mut i, "--config")?;
                                        config = Some(expand_tilde(&v, &home));
                                    }
                                    "--state-dir" => {
                                        let v = take_val(&args, &mut i, "--state-dir")?;
                                        state_dir = Some(expand_tilde(&v, &home));
                                    }
                                    other => {
                                        return Err(SetupError::Config(format!(
                                            "unknown `outline auto-dream status` option: `{other}`"
                                        )));
                                    }
                                }
                                i += 1;
                            }
                            let report =
                                inspect_auto_dream_status(config.as_deref(), state_dir.as_deref())?;
                            println!("{}", serde_json::to_string_pretty(&report)?);
                            Ok(())
                        }
                        "uninstall" => {
                            let out = uninstall_auto_dream()?;
                            println!("{}", serde_json::to_string_pretty(&out)?);
                            Ok(())
                        }
                        other => Err(SetupError::Config(format!(
                            "unknown `outline auto-dream` subcommand: `{other}`"
                        ))),
                    }
                }
                other => Err(SetupError::Config(format!(
                    "unknown `kite-setup outline` subcommand: `{other}`"
                ))),
            }
        }
        other => Err(SetupError::Config(format!(
            "unknown `kite-setup` subcommand: `{other}`; run `kite-setup --help`"
        ))),
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    if let Err(err) = run_cli(args) {
        eprintln!("kite-setup error: {err}");
        process::exit(1);
    }
}
