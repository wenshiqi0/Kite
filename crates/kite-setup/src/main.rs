use kite_setup::{
    Result, SetupError, current_username, expand_tilde,
    host::{DEFAULT_ACP_PORT, DEFAULT_GITHUB_REPO, HostSetupOptions, setup_host},
    outline::{
        DEFAULT_OUTLINE_PORT, ImportKnowledgeOptions, OutlineDeployOptions, configure_mcp,
        create_api_key_from_container, deploy_outline, import_knowledge, root_bootstrap,
        run_mcp_stdio,
    },
    sunshine::{
        DEFAULT_SUNSHINE_PORT, SunshineSetupOptions, root_bootstrap_sunshine,
        setup_sunshine_standalone,
    },
    tailscale::inspect_tailscale,
    user_home,
};
use std::{env, path::PathBuf, process};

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
        --skip-sunshine            Skip Sunshine remote-desktop host setup
        --migrate-node             Stop pre-liveUpgrade node during one-time migration
        --skip-acp                 Skip provisioning/restarting kite-acp.service
        --enable-tailscale-ssh     Enable `tailscale set --ssh` if not yet enabled
        --no-self-install          Do not copy kite-setup to ~/.local/bin/kite-setup

  kite-setup sunshine [setup | status | root-bootstrap] [OPTIONS]
      Bootstrap, reconcile, or inspect Sunshine remote-desktop streaming & auto-PIN pairing:
        setup [--port <PORT>] [--with-input-rules] [--force-install]
        root-bootstrap [--user <USER>] [--install-deb]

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

  kite-setup outline mcp [--config <PATH>]
      Run the stdio JSON-RPC `knowledge` MCP server (`search`, `read`, `submit`).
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
                    let mut i = 2usize;
                    while i < args.len() {
                        match args[i].as_str() {
                            "--config" => {
                                let v = take_val(&args, &mut i, "--config")?;
                                cfg = Some(expand_tilde(&v, &home));
                            }
                            other => {
                                return Err(SetupError::Config(format!(
                                    "unknown `outline mcp` option: `{other}`"
                                )));
                            }
                        }
                        i += 1;
                    }
                    run_mcp_stdio(cfg.as_deref())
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
