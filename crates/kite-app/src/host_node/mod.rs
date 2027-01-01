//! Desktop host application runtime. Native panels consume its structured CLI only.
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::{FileTypeExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    process::Command,
    sync::{Mutex, RwLock, Semaphore},
    task::JoinSet,
};

mod account_usage;
mod acp;
mod bridge;
mod cache;
mod configuration;
mod desktop;
mod docs;
mod exec_harness;
mod handoff;
mod launchd;
mod lifecycle;
#[cfg(target_os = "macos")]
mod macos;
mod mcp;
mod notifications;
mod proxy;
mod push;
mod resources;
mod turn_params;
mod upgrade;
mod wire;
mod worktrees;
pub type Result<T> = std::result::Result<T, Error>;
pub const API: u64 = 1;
// The standalone version probe and generation handshake use the same contract.
const HANDOVER_BACKEND_PROTOCOL: u64 = 5;
const LIMIT: usize = 16 * 1024;
const SERVICE_TIMEOUT: Duration = Duration::from_secs(4);
const STATUS_TIMEOUT: Duration = Duration::from_secs(5);
const SERVICE_CACHE_TTL: Duration = Duration::from_secs(3);

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("node configuration: {0}")]
    Config(&'static str),
    #[error("node protocol: {0}")]
    Protocol(&'static str),
    #[error("Kite Node unavailable: {0}")]
    Unavailable(String),
    #[error("node request failed: {0}")]
    Remote(String),
}
pub fn version() -> &'static str {
    include_str!("../../../../android/version.properties")
        .lines()
        .find_map(|l| l.strip_prefix("versionName="))
        .unwrap_or("unknown")
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Service {
    pub name: String,
    pub unit: String,
    #[serde(default)]
    pub external: bool,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Config {
    #[serde(default)]
    pub configuration_version: u32,
    pub node_id: String,
    #[serde(default)]
    pub machine: String,
    pub socket: PathBuf,
    pub backend: PathBuf,
    // Keep the on-disk key readable by both generations during a live handover.
    #[serde(default, rename = "herdr")]
    pub terminal_path: PathBuf,
    pub bun: PathBuf,
    pub systemctl: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub launchctl: Option<PathBuf>,
    #[serde(default = "crate::resources::default_agent_memory_limit")]
    pub agent_memory_limit_bytes: u64,
    #[serde(skip)]
    pub source_path: Option<PathBuf>,
    #[serde(default)]
    pub push_service_account: Option<PathBuf>,
    pub services: Vec<Service>,
    #[serde(default)]
    pub sunshine: Option<configuration::Sunshine>,
    #[serde(default)]
    pub environment: BTreeMap<String, String>,
}
impl Config {
    fn validate(&self) -> Result<()> {
        if self.agent_memory_limit_bytes < 256 * 1024 * 1024
            || self.agent_memory_limit_bytes > 1024 * crate::resources::GIB
        {
            return Err(Error::Config("invalid agent memory limit"));
        }
        if self.node_id.is_empty()
            || self.configuration_version > 1
            || self.machine.chars().any(char::is_control)
            || !self.socket.is_absolute()
            || !self.backend.is_absolute()
            || (!self.terminal_path.as_os_str().is_empty()
                && self.terminal_path.as_os_str() != "none"
                && !self.terminal_path.is_absolute())
            || !self.bun.is_absolute()
            || !self.systemctl.is_absolute()
            || self
                .launchctl
                .as_ref()
                .is_some_and(|path| !path.is_absolute())
            || self
                .push_service_account
                .as_ref()
                .is_some_and(|path| !path.is_absolute())
        {
            return Err(Error::Config("absolute paths and node identity required"));
        }
        if self.services.len() > 8
            || self.services.iter().any(|s| {
                s.name.is_empty()
                    || s.unit.starts_with('-')
                    || (self.launchctl.is_none() && !s.unit.ends_with(".service"))
                    || !s
                        .unit
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"@_.-".contains(&b))
            })
        {
            return Err(Error::Config("invalid service unit"));
        }
        if self.environment.keys().any(|k| {
            ![
                "DISPLAY",
                "XAUTHORITY",
                "XDG_RUNTIME_DIR",
                "DBUS_SESSION_BUS_ADDRESS",
                "XDG_SESSION_TYPE",
                "XDG_CURRENT_DESKTOP",
                "PATH",
                "KITE_ENABLE_DSH",
                "KITE_DSH_COMMAND",
                "KITE_DSH_PROVIDER",
                "KITE_DSH_MODEL",
                "KITE_DSH_HEALTH_URL",
                "KITE_ENABLE_PLY",
                "KITE_PLY_COMMAND",
                "KITE_PLY_PROVIDER",
                "KITE_PLY_MODEL",
                "KITE_PLY_HEALTH_URL",
                "KITE_ENABLE_ANTIGRAVITY",
                "KITE_ANTIGRAVITY_COMMAND",
                "KITE_ENABLE_PI",
                "KITE_PI_COMMAND",
                "KITE_PI_PROVIDER",
                "KITE_PI_MODEL",
                "PI_CODING_AGENT_DIR",
                "GEMINI_API_KEY",
                "AGY_ADC_AUTH",
                "OPENAI_API_KEY",
                "ANTHROPIC_API_KEY",
                "DEEPSEEK_API_KEY",
                "MIMO_API_KEY",
                "DSH_HOME",
            ]
            .contains(&k.as_str())
        }) {
            return Err(Error::Config("unsupported environment key"));
        }
        if let Some(sunshine) = &self.sunshine {
            sunshine.validate()?;
        }
        Ok(())
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct NodeRequest {
    pub method: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub params: Value,
}
impl NodeRequest {
    fn new(method: &str) -> Self {
        Self {
            method: method.into(),
            args: vec![],
            params: json!({}),
        }
    }
}
struct Node {
    config: Config,
    started: Instant,
    requests: AtomicU64,
    backend_calls: AtomicU64,
    lifecycle_last_scan: AtomicU64,
    lifecycle_reclaimed: AtomicU64,
    lifecycle_scan: Mutex<()>,
    lifecycle_wake: tokio::sync::Notify,
    notification_wake: Arc<tokio::sync::Notify>,
    turns: turn_params::Turns,
    backend_cache: cache::BackendCache,
    resources: resources::Resources,
    account_usage: account_usage::AccountUsageCache,
    permits: Arc<Semaphore>,
    notifications: Option<notifications::Journal>,
    push: Option<push::Push>,
    notification_problem: Option<String>,
    push_problem: Option<String>,
    services: Mutex<Option<(Instant, String, Vec<Value>)>>,
    integration_health: Mutex<Option<(Instant, String, Value)>>,
    upgrade: Option<upgrade::Handover>,
    observation_gate: RwLock<()>,
}
struct NodeLock(fs::File);
impl Drop for NodeLock {
    fn drop(&mut self) {
        // A concurrently spawning child may briefly inherit the open file
        // description before exec closes it. Release ownership explicitly.
        let _ = self.0.unlock();
    }
}

pub fn run(mut args: Vec<String>) -> Result<i32> {
    if args.first().map(String::as_str) == Some("service-exec") {
        return configuration::service_exec(&args[1..]);
    }
    #[cfg(target_os = "macos")]
    if args.first().map(String::as_str) == Some("host") {
        return macos::run(&args[1..]);
    }
    let socket_option = leading_option(&mut args, "--socket")?.map(PathBuf::from);
    match args.first().map(String::as_str) {
        Some("acp") => return acp::cli(&args[1..]),
        Some("docs") => return docs::cli(&args[1..]),
        Some("exec-harness") => return exec_harness::run(socket_option, &args[1..]),
        Some("--skill") => return docs::cli(&["skill".into()]),
        Some("desktop") if args.get(1).is_some_and(|s| s == "--help" || s == "-h") => {
            return docs::cli(&["desktop".into()]);
        }
        Some("--help" | "-h") => {
            println!(
                "Kite host CLI\n  kite docs [TOPIC ...]    Concise agent guides (offline)\n  kite desktop ACTION     Configured host desktop\n  kite worktrees ACTION   List, create, or remove Git worktrees\n  kite status | sessions [release-archived] | notifications | ensure all\n  kite mcp                Standard stdio MCP\n  --socket PATH           Select the private Node listener"
            );
            return Ok(0);
        }
        _ => {}
    }
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()?;
    let result = runtime.block_on(async {
        let socket = socket_option
            .or_else(|| std::env::var_os("KITE_NODE_SOCKET").map(PathBuf::from))
            .unwrap_or(default_path(".local/state/kite/node/host.sock")?);
        let command = args.first().map(String::as_str).unwrap_or("status");
        match command {
            "terminal" if args.len()==3 && matches!(args[1].as_str(), "attach"|"observe") => {
                use std::os::unix::process::CommandExt;
                let status=rpc(&socket,NodeRequest::new("status")).await?;
                if status["terminalBackend"]!="herdr_core" {return Err(Error::Config("terminal attach requires Herdr Core"));}
                let path=status["configuration"]["terminal"]["executable"].as_str().ok_or(Error::Config("Core unavailable"))?;
                let target=kite_terminal::normalize_handle(&args[2]).map_err(|_|Error::Config("invalid terminal address"))?;
                let mut attach=std::process::Command::new(path);
                attach.arg("attach");
                if args[1]=="observe"{attach.arg("--observe");}
                Err(attach.args(["--",target]).exec().into())
            }
            "version" | "--version" => {
                println!(
                    "{}",
                    json!({"version":version(),"api":API,"backendProtocol":HANDOVER_BACKEND_PROTOCOL,"harnessApi":2,"worktreeApi":1,"handoffApi":1,"terminalBackends":["herdr_core","none"],"liveUpgrade":if cfg!(target_os = "linux") {1} else {0},"generationLaunch":if cfg!(target_os = "linux") {1} else {0},"docsApi":1,"desktopApi":if cfg!(target_os = "linux") {1} else {0},"desktopHandoffApi":1,"pushChannels":["fcm","ntfy","unifiedpush"],"resourceApi":if cfg!(target_os = "linux") {1} else {0},"execHarnessApi":if cfg!(target_os = "linux") {1} else {0},"nativeProxyApi":1})
                );
                Ok(0)
            }
            "serve" => {
                let activated = args.iter().any(|s| s == "--activated");
                if activated && cfg!(target_os = "macos") {return Err(Error::Config("systemd socket activation is not supported on macOS"));}
                let replacement = args.iter().any(|s| s == "--handover");
                let bootstrap = args.iter().any(|s| s == "--generation-bootstrap");
                args.retain(|s| s != "--activated" && s != "--handover" && s != "--generation-bootstrap");
                let config = if args.len() == 3 && args[1] == "--config" {
                    PathBuf::from(&args[2])
                } else if args.len() == 1 {
                    default_path(".config/kite/node.json")?
                } else {
                    return Err(Error::Config("serve accepts only --config PATH"));
                };
                if replacement && !activated {
                    return Err(Error::Config("handover requires an activated listener"));
                }
                if bootstrap {
                    if !replacement { return Err(Error::Config("generation bootstrap requires handover")); }
                    upgrade::prepare_replacement().await?;
                }
                let mut data: Config = serde_json::from_slice(&fs::read(&config)?)?;
                data.source_path = Some(fs::canonicalize(&config)?);
                data.validate()?;
                if activated {
                    serve_runtime(data, Some((config, replacement))).await?;
                } else {
                    serve(data).await?;
                }
                Ok(0)
            }
            "sessions" if args.get(1).map(String::as_str) == Some("release-archived") => {
                if args.len() != 2 { return Err(Error::Config("sessions release-archived accepts no arguments")); }
                println!("{}", rpc(&socket, NodeRequest::new("sessions-release-archived")).await?);
                Ok(0)
            }
            "resources" => {
                let mut rest: Vec<&str> = args[1..].iter().map(String::as_str).collect();
                let compressed = rest
                    .iter()
                    .position(|flag| *flag == "--compressed")
                    .map(|index| rest.remove(index))
                    .is_some();
                let method = match rest.as_slice() {
                    [] => "resources",
                    ["--summary"] => "resource-summary",
                    ["--placement"] => "resource-placement",
                    ["--history"] => "resource-history",
                    _ => return Err(Error::Config("resources accepts only --summary, --placement or --history")),
                };
                let value = rpc(&socket, NodeRequest::new(method)).await?;
                if compressed {
                    use std::io::Write;
                    let bytes = serde_json::to_vec(&value)?;
                    let mut encoder =
                        flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
                    encoder.write_all(&bytes)?;
                    std::io::stdout().write_all(&encoder.finish()?)?;
                } else {
                    println!("{value}");
                }
                Ok(0)
            }
            "account-usage" => {
                if args.len() != 1 {
                    return Err(Error::Config("account-usage accepts no arguments"));
                }
                println!("{}", rpc(&socket, NodeRequest::new("account-usage")).await?);
                Ok(0)
            }
            "worktrees" => {
                let request = worktrees::cli(&args[1..]).await?;
                println!("{}", rpc(&socket, request).await?);
                Ok(0)
            }
            "session-handoff-brief" => {
                let request = handoff::cli(&args[1..])?;
                println!("{}", rpc(&socket, request).await?);
                Ok(0)
            }
            "resource-limit" => {
                if args.len()!=3 || args[1]!="--bytes" { return Err(Error::Config("resource-limit requires --bytes N")); }
                let limit=args[2].parse::<u64>().map_err(|_|Error::Config("invalid memory limit"))?;
                println!("{}",rpc(&socket,NodeRequest{method:"resource-limit".into(),args:vec![],params:json!({"limit_bytes":limit})}).await?);
                Ok(0)
            }
            "resource-admit" => {
                if args.len()!=5 || args[1]!="--pane" || args[3]!="--pid" { return Err(Error::Config("resource-admit requires pane and pid")); }
                let pid=args[4].parse::<u32>().map_err(|_|Error::Config("invalid resource pid"))?;
                println!("{}",rpc(&socket,NodeRequest{method:"resource-admit".into(),args:vec![],params:json!({"pane":args[2],"pid":pid})}).await?);
                Ok(0)
            }
            "resource-ready" => {
                if args.len()!=3 || args[1]!="--pid" { return Err(Error::Config("resource-ready requires --pid N")); }
                let pid=args[2].parse::<u32>().map_err(|_|Error::Config("invalid resource pid"))?;
                println!("{}",rpc(&socket,NodeRequest{method:"resource-ready".into(),args:vec![],params:json!({"pid":pid})}).await?);
                Ok(0)
            }
            "spawn-generation" => {
                if args.len() != 3 || args[1] != "--config" {
                    return Err(Error::Config("spawn-generation requires --config PATH"));
                }
                // This short-lived launcher exits so the new generation is
                // adopted by the user manager before MAINPID is transferred.
                std::process::Command::new(std::env::current_exe()?)
                    .args(["serve", "--config", &args[2], "--activated", "--handover", "--generation-bootstrap"])
                    .stdin(Stdio::inherit()).stdout(Stdio::inherit()).stderr(Stdio::inherit())
                    .spawn()?;
                Ok(0)
            }
            "upgrade" => {
                if args.len() != 3 || args[1] != "--binary" {
                    return Err(Error::Config("upgrade requires --binary PATH"));
                }
                let mut request = NodeRequest::new("upgrade");
                request.params = json!({"binary": args[2]});
                println!("{}", rpc(&socket, request).await?);
                Ok(0)
            }
            "backend" => {
                bridge::client(
                    &socket,
                    NodeRequest {
                        method: "backend".into(),
                        args: args[1..].to_vec(),
                        params: json!({}),
                    },
                )
                .await
            }
            "terminal-api" => {
                bridge::client(
                    &socket,
                    NodeRequest {
                        method: "terminal-api".into(),
                        args: args[1..].to_vec(),
                        params: json!({}),
                    },
                )
                .await
            }
            "push-register" => {
                if args.len() != 1 {
                    return Err(Error::Config("push registration uses stdin only"));
                }
                let mut request = NodeRequest::new("push-register");
                request.params = tokio::time::timeout(
                    Duration::from_secs(10),
                    read_json(&mut BufReader::new(tokio::io::stdin())),
                )
                .await
                .map_err(|_| Error::Protocol("push registration input timed out"))??;
                println!("{}", rpc(&socket, request).await?);
                Ok(0)
            }
            "mcp" => {
                mcp::serve(&socket).await?;
                Ok(0)
            }
            "desktop-handoff" => {
                if args.len() != 1 {
                    return Err(Error::Config("desktop-handoff accepts no arguments"));
                }
                println!("{}", rpc(&socket, NodeRequest::new("desktop-handoff")).await?);
                Ok(0)
            }
            "desktop" => {
                if args.len() == 2 && args[1] == "handoff" {
                    println!("{}", rpc(&socket, NodeRequest::new("desktop-handoff")).await?);
                    return Ok(0);
                }
                let cli=desktop::cli(&args[1..])?;
                let mut request=NodeRequest::new("desktop");request.params=serde_json::to_value(&cli.request)?;
                let mut value=rpc(&socket,request).await?;
                if let Some(output)=cli.output && let Some(bytes)=desktop::image(&socket,&value)? {
                    let output=std::env::current_dir()?.join(output);
                    if let Some(parent)=output.parent(){ fs::create_dir_all(parent)?; }
                    fs::write(&output,bytes)?;fs::set_permissions(&output,fs::Permissions::from_mode(0o600))?;
                    value["path"]=json!(output);
                }
                println!("{value}");Ok(0)
            }
            "captured-display" => {
                if args.len() != 2 || args[1].parse::<u16>().is_err() { return Err(Error::Config("captured-display requires a port")); }
                let mut request = NodeRequest::new("captured-display"); request.args = args[1..].to_vec();
                println!("{}", rpc(&socket,request).await?); Ok(0)
            }
            "status" | "api-version" | "sessions" | "ensure" | "notifications"
            | "notification-get" => {
                let method = if command == "api-version" {
                    "status"
                } else {
                    command
                };
                let mut request = NodeRequest::new(method);
                if command == "status" && args.get(1).map(String::as_str) == Some("--refresh") {
                    request.params = json!({"refresh": true});
                }
                if command == "ensure" {
                    request.params =
                        json!({"service":args.get(1).map(String::as_str).unwrap_or("all")});
                }
                if command == "notifications" {
                    if args.len() == 3 && args[1] == "--after" {
                        request.params = json!({"after":args[2]});
                    } else if args.len() != 1 {
                        return Err(Error::Config("notifications accepts only --after CURSOR"));
                    }
                }
                if command == "notification-get" {
                    if args.len() != 2 {
                        return Err(Error::Config("notification-get requires ID"));
                    }
                    request.params = json!({"id":args[1]});
                }
                println!("{}", rpc(&socket, request).await?);
                Ok(0)
            }
            _ => Err(Error::Config("unknown command")),
        }
    });
    runtime.shutdown_background();
    result
}
fn leading_option(args: &mut Vec<String>, name: &str) -> Result<Option<String>> {
    if args.first().map(String::as_str) != Some(name) {
        return Ok(None);
    }
    if args.len() < 3 {
        return Err(Error::Config("global option requires a value and command"));
    }
    args.remove(0);
    Ok(Some(args.remove(0)))
}
fn default_path(suffix: &str) -> Result<PathBuf> {
    Ok(PathBuf::from(std::env::var_os("HOME").ok_or(Error::Config("HOME missing"))?).join(suffix))
}

pub async fn json_line<W: AsyncWrite + Unpin, T: Serialize>(out: &mut W, value: &T) -> Result<()> {
    let mut bytes = serde_json::to_vec(value)?;
    bytes.push(b'\n');
    out.write_all(&bytes).await?;
    out.flush().await?;
    Ok(())
}
pub async fn read_json<R: AsyncBufRead + Unpin>(input: &mut R) -> Result<Value> {
    read_json_bounded(input, LIMIT).await
}
pub async fn read_json_bounded<R: AsyncBufRead + Unpin>(
    input: &mut R,
    limit: usize,
) -> Result<Value> {
    let mut bytes = vec![];
    let n = input
        .take((limit + 1) as u64)
        .read_until(b'\n', &mut bytes)
        .await?;
    if n == 0 || n > limit || bytes.last() != Some(&b'\n') {
        return Err(Error::Protocol("invalid request size or boundary"));
    }
    Ok(serde_json::from_slice(&bytes)?)
}
pub async fn rpc(socket: &Path, request: NodeRequest) -> Result<Value> {
    let timeout = if request.method == "upgrade" {
        Duration::from_secs(60)
    } else if request.method == "status" {
        STATUS_TIMEOUT
    } else if request.method == "desktop" {
        let wait_ms = request
            .params
            .get("wait_ms")
            .and_then(Value::as_u64)
            .unwrap_or(desktop::DEFAULT_LOCK_WAIT_MS)
            .min(desktop::MAX_LOCK_WAIT_MS);
        Duration::from_millis(wait_ms) + Duration::from_secs(30)
    } else {
        Duration::from_secs(30)
    };
    tokio::time::timeout(timeout, async {
        let mut stream = UnixStream::connect(socket)
            .await
            .map_err(|e| Error::Unavailable(e.to_string()))?;
        json_line(&mut stream, &request).await?;
        // Control responses are bounded independently from the streaming backend.
        let mut bytes = vec![];
        BufReader::new(stream)
            .take(4 * 1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > 4 * 1024 * 1024 {
            return Err(Error::Protocol("control response too large"));
        }
        let response: Value = serde_json::from_slice(&bytes)?;
        if response["ok"] != true {
            return Err(Error::Remote(
                response["error"]
                    .as_str()
                    .unwrap_or("request rejected")
                    .into(),
            ));
        }
        Ok(response["result"].clone())
    })
    .await
    .map_err(|_| Error::Protocol("node request timed out"))?
}

async fn serve(config: Config) -> Result<()> {
    serve_runtime(config, None).await
}
async fn serve_runtime(mut config: Config, activated: Option<(PathBuf, bool)>) -> Result<()> {
    let directory = config
        .socket
        .parent()
        .ok_or(Error::Config("socket has no parent"))?;
    let existed = directory.exists();
    fs::create_dir_all(directory)?;
    if fs::symlink_metadata(directory)?.file_type().is_symlink() {
        return Err(Error::Config("socket directory is a symlink"));
    }
    if existed && fs::metadata(directory)?.permissions().mode() & 0o077 != 0 {
        return Err(Error::Config("socket directory must already be private"));
    }
    if !existed {
        fs::set_permissions(directory, fs::Permissions::from_mode(0o700))?;
    }
    let _lock = if activated.is_none() {
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(directory.join("node.lock"))?;
        file.try_lock()
            .map_err(|_| Error::Config("node already running"))?;
        Some(NodeLock(file))
    } else {
        None
    };
    if activated.is_none()
        && let Ok(meta) = fs::symlink_metadata(&config.socket)
    {
        if !meta.file_type().is_socket() {
            return Err(Error::Config("socket path is not a socket"));
        }
        fs::remove_file(&config.socket)?;
    }
    if activated.is_some() {
        let source = format!(
            "{}{}",
            String::from_utf8_lossy(kite_agent::composer::BACKEND_SOURCE),
            String::from_utf8_lossy(kite_agent::composer::DSH_PLUGIN_SOURCE)
        );
        let generation = config
            .backend
            .parent()
            .ok_or(Error::Config("missing adapter directory"))?
            .join("adapters")
            .join(kite_agent::fingerprint(&source));
        config.backend = generation.join("host.js");
    }
    if let Some(parent) = config.backend.parent() {
        fs::create_dir_all(parent)?;
    }
    let pending = config.backend.with_extension("pending");
    fs::write(&pending, kite_agent::composer::BACKEND_SOURCE)?;
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o700))?;
    fs::rename(pending, &config.backend)?;
    let plugin = config.backend.with_file_name("dsh-plugin.mjs");
    let pending = plugin.with_extension("pending");
    fs::write(&pending, kite_agent::composer::DSH_PLUGIN_SOURCE)?;
    fs::set_permissions(&pending, fs::Permissions::from_mode(0o600))?;
    fs::rename(pending, plugin)?;
    let listener = if activated.is_some() {
        upgrade::inherited_listener(&config.socket)?
    } else {
        let listener = UnixListener::bind(&config.socket)?;
        fs::set_permissions(&config.socket, fs::Permissions::from_mode(0o600))?;
        listener
    };
    let handover = activated
        .as_ref()
        .map(|(path, _)| upgrade::Handover::new(path, &listener))
        .transpose()?;
    let (journal, notification_problem) =
        match notifications::Journal::open(directory, &config.node_id) {
            Ok(journal) => (Some(journal), None),
            Err(error) => (None, Some(error.to_string())),
        };
    let (push, push_problem) = match push::Push::open(directory) {
        Ok(push) => (Some(push), None),
        Err(error) => (None, Some(error.to_string())),
    };
    let resources = resources::Resources::open(directory, config.agent_memory_limit_bytes)?;
    let turns = turn_params::Turns::new(handover.as_ref().map(|_| directory));
    let node = Arc::new(Node {
        config,
        started: Instant::now(),
        requests: AtomicU64::new(0),
        backend_calls: AtomicU64::new(0),
        lifecycle_last_scan: AtomicU64::new(0),
        lifecycle_reclaimed: AtomicU64::new(0),
        lifecycle_scan: Mutex::new(()),
        lifecycle_wake: tokio::sync::Notify::new(),
        notification_wake: Arc::new(tokio::sync::Notify::new()),
        turns,
        backend_cache: cache::BackendCache::default(),
        resources,
        account_usage: Default::default(),
        permits: Arc::new(Semaphore::new(64)),
        notifications: journal,
        push,
        notification_problem,
        push_problem,
        services: Mutex::new(None),
        integration_health: Mutex::new(None),
        upgrade: handover,
        observation_gate: RwLock::new(()),
    });
    if let Some((_, replacement)) = activated {
        if replacement {
            upgrade::activate_replacement(&node).await?;
        } else {
            upgrade::notify(&node.config, std::process::id()).await?;
        }
    }
    let _notification_watch = notifications::start(&node);
    let _lifecycle_watch = lifecycle::start(&node);
    let _resource_watch = resources::start(&node);
    let _push_watch = push::start(&node);
    let mut connections = JoinSet::new();
    loop {
        let accepted = tokio::select! {
            biased;
            _ = async {
                if let Some(upgrade) = &node.upgrade { upgrade.drain.notified().await }
                else { std::future::pending::<()>().await }
            } => break,
            _ = connections.join_next(), if !connections.is_empty() => continue,
            accepted = listener.accept() => accepted?,
        };
        let (stream, _) = accepted;
        let permit = match node.permits.clone().try_acquire_owned() {
            Ok(p) => p,
            Err(_) => continue,
        };
        let node = node.clone();
        connections.spawn(async move {
            let _permit = permit;
            if let Err(error) = node.connection(stream).await {
                eprintln!("node request: {error}");
            }
        });
    }
    drop(listener);
    drop(_notification_watch);
    drop(_push_watch);
    // Existing bridges and in-flight operations finish in their own generation.
    while connections.join_next().await.is_some() {}
    Ok(())
}

impl Node {
    fn draining(&self) -> bool {
        self.upgrade
            .as_ref()
            .is_some_and(|u| u.draining.load(Ordering::Acquire))
    }
    fn notification_journal(&self) -> Result<&notifications::Journal> {
        self.notifications.as_ref().ok_or(Error::Protocol(
            "notification journal unavailable; existing file preserved",
        ))
    }
    fn push_registry(&self) -> Result<&push::Push> {
        self.push.as_ref().ok_or(Error::Protocol(
            "push registry unavailable; existing file preserved",
        ))
    }
    async fn connection(&self, stream: UnixStream) -> Result<()> {
        let (read, mut write) = stream.into_split();
        let mut read = BufReader::new(read);
        let value = tokio::time::timeout(Duration::from_secs(10), read_json(&mut read))
            .await
            .map_err(|_| Error::Protocol("request header timed out"))??;
        let request: NodeRequest = serde_json::from_value(value)?;
        self.requests.fetch_add(1, Ordering::Relaxed);
        if request.method == "backend" || request.method == "terminal-api" {
            let prepared = self.command_with_config(&request);
            match prepared {
                Ok((config, command)) => {
                    if let Some(policy) = cache::policy_for_request(&request) {
                        let key = cache::CacheKey::new(
                            &self.config.bun,
                            &self.config.backend,
                            &config,
                            &request.args,
                        );
                        let mut pending = Some(command);
                        match self
                            .backend_cache
                            .get_or_run(key, policy, || {
                                let command = pending
                                    .take()
                                    .unwrap_or_else(|| self.build_command(&config, &request));
                                async move {
                                    self.backend_calls.fetch_add(1, Ordering::Relaxed);
                                    cache::capture_command(command, policy.timeout()).await
                                }
                            })
                            .await
                        {
                            Ok(response) => {
                                json_line(&mut write, &json!({"ok":true})).await?;
                                return bridge::write_cached(
                                    read,
                                    write,
                                    &response.stdout,
                                    &response.stderr,
                                    response.exit_code,
                                )
                                .await;
                            }
                            Err(error) => {
                                return json_line(
                                    &mut write,
                                    &json!({"ok":false,"error":error.to_string()}),
                                )
                                .await;
                            }
                        }
                    }
                    let mutates = cache::mutates_backend_state(&request);
                    if mutates {
                        self.backend_cache.invalidate();
                    }
                    let is_proxy = request.method == "backend"
                        && request.args.first().map(String::as_str) == Some("proxy");
                    let native_proxy_pane = if is_proxy
                        && request.args.len() == 3
                        && request.args[1] == "--pane"
                        && proxy::handles_natively(&request.args[2])
                    {
                        Some(request.args[2].as_str())
                    } else {
                        None
                    };
                    if is_proxy {
                        self.notification_wake.notify_one();
                    }
                    self.backend_calls.fetch_add(1, Ordering::Relaxed);
                    json_line(&mut write, &json!({"ok":true})).await?;
                    let context = if is_proxy {
                        request
                            .args
                            .get(2)
                            .map(|pane| self.turns.open(pane, self.notification_wake.clone()))
                    } else {
                        None
                    };
                    let result = if let Some(pane) = native_proxy_pane {
                        proxy::serve(read, write, pane, &config, context).await
                    } else {
                        bridge::server(read, write, command, context).await
                    };
                    if mutates {
                        self.backend_cache.invalidate();
                    }
                    if result.is_ok() {
                        if wakes_lifecycle(&request) {
                            self.lifecycle_wake.notify_one();
                        }
                        if wakes_notifications(&request) {
                            self.notification_wake.notify_one();
                        }
                    }
                    result
                }
                Err(error) => {
                    json_line(&mut write, &json!({"ok":false,"error":error.to_string()})).await
                }
            }
        } else {
            let result = self.control(&request).await;
            let response = match result {
                Ok(v) => json!({"ok":true,"result":v}),
                Err(e) => json!({"ok":false,"error":e.to_string()}),
            };
            json_line(&mut write, &response).await
        }
    }
    fn build_command(&self, config: &Config, request: &NodeRequest) -> Command {
        let mut command = Command::new(&self.config.bun);
        command.arg(&self.config.backend);
        if request.method == "terminal-api" {
            command.arg("terminal-api");
        }
        command.args(&request.args);
        command.envs(&config.environment);
        command
            .env(
                "KITE_AGENT_RESOURCE_CONTROL",
                if cfg!(target_os = "linux") { "1" } else { "0" },
            )
            .env("KITE_HOST_BACKEND_PATH", &self.config.backend);
        #[cfg(target_os = "linux")]
        if !config.environment.contains_key("KITE_NODE_EXEC_HARNESS") {
            command.env("KITE_NODE_EXEC_HARNESS", "1");
        }
        if !config.environment.contains_key("KITE_NODE_BIN")
            && let Ok(exe) = std::env::current_exe()
        {
            command.env("KITE_NODE_BIN", exe);
        }
        if !config.environment.contains_key("KITE_NODE_SOCKET") {
            command.env("KITE_NODE_SOCKET", &self.config.socket);
        }
        if request
            .args
            .first()
            .is_some_and(|arg| arg == "catalog-watch")
            && let Some(journal) = &self.notifications
        {
            command.env("KITE_NOTIFICATION_JOURNAL", journal.path());
        }
        command
    }
    fn command_with_config(&self, request: &NodeRequest) -> Result<(Config, Command)> {
        let config = self.config.current()?;
        validate_args(&config, request)?;
        let command = self.build_command(&config, request);
        Ok((config, command))
    }
    async fn control(&self, request: &NodeRequest) -> Result<Value> {
        let _registration = if matches!(
            request.method.as_str(),
            "push-register"
                | "resource-admit"
                | "resource-ready"
                | "resource-limit"
                | "sessions-release-archived"
        ) {
            let gate = self.observation_gate.read().await;
            if self.draining() {
                return Box::pin(rpc(&self.config.socket, request.clone())).await;
            }
            Some(gate)
        } else {
            None
        };
        match request.method.as_str() {
            "standalone-params" if request.args.len() == 2 => {
                let (pane, thread) = (&request.args[0], &request.args[1]);
                if proxy::is_harness_pane(pane) {
                    return proxy::harness_params(&self.config.current()?, pane, thread).await;
                }
                self.turns.lookup(pane, thread).await
            }
            "captured-display" => {
                if request.args.len() != 1 || request.args[0].parse::<u16>().is_err() {
                    return Err(Error::Protocol("invalid capture port"));
                }
                let mut command = Command::new(&self.config.bun);
                command
                    .arg(&self.config.backend)
                    .arg("captured-display")
                    .args(&request.args)
                    .envs(&self.config.environment)
                    .env("KITE_HOST_BACKEND_PATH", &self.config.backend);
                Ok(serde_json::from_slice(&bounded_output(command).await?)?)
            }
            "sessions-release-archived" => {
                let cleanup = lifecycle::scan(self).await?;
                self.backend_cache.invalidate();
                Ok(serde_json::to_value(cleanup)?)
            }
            "resources" => Ok(serde_json::to_value(self.resources.profile(self).await)?),
            "resource-summary" => {
                let mut profile = self.resources.profile(self).await;
                profile.history.clear();
                profile.processes.clear();
                Ok(serde_json::to_value(profile)?)
            }
            "resource-history" => Ok(self.resources.history().await),
            "resource-placement" => Ok(json!({"score": self.resources.placement().await})),
            "account-usage" => Ok(serde_json::to_value(
                self.account_usage.read(account_usage::fetch(self)).await?,
            )?),
            "worktrees-list" => worktrees::list(&self.config.current()?, &request.params).await,
            "worktrees-create" => {
                let result = worktrees::create(&self.config.current()?, &request.params).await;
                self.backend_cache.invalidate();
                result
            }
            "worktrees-remove" => {
                let result = worktrees::remove(&self.config.current()?, &request.params).await;
                self.backend_cache.invalidate();
                result
            }
            "session-handoff-brief" => {
                handoff::brief(&self.config.current()?, &request.params).await
            }
            "resource-limit" => Ok(serde_json::to_value(
                self.resources
                    .set_limit(
                        self,
                        request.params["limit_bytes"]
                            .as_u64()
                            .ok_or(Error::Protocol("memory limit required"))?,
                    )
                    .await?,
            )?),
            "resource-admit" => {
                let result = self
                    .resources
                    .admit(
                        self,
                        request.params["pane"].as_str().unwrap_or_default(),
                        u32::try_from(request.params["pid"].as_u64().unwrap_or(0))
                            .map_err(|_| Error::Protocol("invalid resource pid"))?,
                    )
                    .await?;
                self.backend_cache.invalidate();
                self.notification_wake.notify_one();
                Ok(result)
            }
            "resource-ready" => {
                let result = self
                    .resources
                    .ready(
                        u32::try_from(request.params["pid"].as_u64().unwrap_or(0))
                            .map_err(|_| Error::Protocol("invalid resource pid"))?,
                    )
                    .await?;
                self.backend_cache.invalidate();
                self.notification_wake.notify_one();
                Ok(result)
            }
            "desktop-handoff" => desktop::handoff(&self.config.current()?).await,
            "desktop" => {
                desktop::execute(
                    &self.config.current()?,
                    desktop::parse(request.params.clone())?,
                )
                .await
            }
            "upgrade" => upgrade::handover(self, request).await,
            "push-register" => {
                let config = self.config.current()?;
                let host_push = push::HostPushConfig::load(&config);
                self.push_registry()?.register(
                    &request.params,
                    self.notification_journal()?.page(None)?.cursor,
                    config.push_service_account.is_some(),
                    &host_push,
                )
            }
            "notification-get" => Ok(serde_json::to_value(
                self.notification_journal()?
                    .event(request.params["id"].as_str().unwrap_or_default())?,
            )?),
            "notifications" => Ok(serde_json::to_value(
                self.notification_journal()?
                    .page(request.params["after"].as_str())?,
            )?),
            "status" => {
                let config = self.config.current()?;
                let refresh = request.params["refresh"] == true;
                let (services, integration) = tokio::join!(
                    self.services(refresh, &config),
                    self.integration_health(refresh, &config)
                );
                let machine = config.machine_name()?;
                let healthy_integration = config.sunshine.is_none()
                    || ((!cfg!(target_os = "linux")
                        || integration["desktop"]["available"] == true)
                        && integration["sunshine"]["available"] == true
                        && integration["sunshine"]["name"].as_str() == Some(machine.as_str()));
                let health = if services.iter().all(|service| service["active"] == true)
                    && healthy_integration
                {
                    "ready"
                } else {
                    "degraded"
                };
                let host_push = push::HostPushConfig::load(&config);
                let push_problem = self
                    .push_problem
                    .clone()
                    .or_else(|| host_push.problem.clone());
                let terminal_backend = detect_terminal_backend(&config);
                let mut status = json!({"api":API,"backendProtocol":kite_agent::composer::BACKEND_PROTOCOL,"harnessApi":2,"worktreeApi":1,"handoffApi":1,"terminalBackends":["herdr_core","none"],"terminalBackend":terminal_backend,"desktopHandoffApi":1,"pushChannels":["fcm","ntfy","unifiedpush"],"version":version(),"health":health,"nodeId":self.config.node_id,"machine":self.config.machine,"pid":std::process::id(),"uptimeSeconds":self.started.elapsed().as_secs(),"requests":self.requests.load(Ordering::Relaxed),"backendCalls":self.backend_calls.load(Ordering::Relaxed),"liveUpgrade":self.upgrade.is_some(),"resourceApi":if cfg!(target_os = "linux") {1} else {0},"execHarnessApi":if cfg!(target_os = "linux") {1} else {0},"nativeProxyApi":1,"sessionLifecycle":{"archivedOnly":true,"scanIntervalSeconds":30,"lastScanMs":self.lifecycle_last_scan.load(Ordering::Relaxed),"reclaimed":self.lifecycle_reclaimed.load(Ordering::Relaxed)},"notificationApi":1,"notificationLastScanMs":self.notifications.as_ref().map(|journal|journal.last_scan.load(Ordering::Relaxed)),"notificationProblem":self.notification_problem,"push":self.push.as_ref().map(|push|push.status(config.push_service_account.is_some(),&host_push)),"pushProblem":push_problem,"services":services});
                status["terminalBridgeApi"] = 2.into();
                if terminal_backend == "herdr_core" {
                    status["coreEventsConnected"] = json!(
                        self.notifications
                            .as_ref()
                            .is_some_and(|journal| journal.core_connected.load(Ordering::Relaxed))
                    );
                }
                status["machine"] = machine.into();
                status["configurationApi"] = 2.into();
                let mut public_cfg = config.public_configuration()?;
                if terminal_backend == "none" {
                    public_cfg["terminal"]["executable"] = Value::Null;
                } else if terminal_backend == "herdr_core" {
                    public_cfg["terminal"]["executable"] =
                        Value::String(effective_terminal_path(&config));
                }
                status["configuration"] = public_cfg;
                status["desktop"] = integration["desktop"].clone();
                status["sunshine"] = integration["sunshine"].clone();
                status["telemetry"] = self.resources.telemetry_summary().await;
                Ok(status)
            }
            "sessions" => {
                let mut c = Command::new(&self.config.bun);
                c.arg(&self.config.backend)
                    .arg("catalog-read")
                    .envs(&self.config.environment);
                let out = bounded_output(c).await?;
                Ok(serde_json::from_slice(&out)?)
            }
            "ensure" => {
                let config = self.config.current()?;
                let name = request.params["service"].as_str().unwrap_or("all");
                if name != "all" && !config.services.iter().any(|s| s.name == name) {
                    return Err(Error::Config("unknown service"));
                }
                let services = self.services(true, &config).await;
                let result = tokio::time::timeout(Duration::from_secs(20), async {
                    for (service, state) in config
                        .services
                        .iter()
                        .zip(&services)
                        .filter(|(s, _)| name == "all" || s.name == name)
                    {
                        if state["active"] == true {
                            continue;
                        }
                        if let Some(control) = &config.launchctl {
                            launchd::start(control, &service.unit).await?;
                            continue;
                        }
                        let mut c = Command::new(&config.systemctl);
                        c.args(["--user", "start", &service.unit]);
                        bounded_output(c).await?;
                    }
                    Ok::<(), Error>(())
                })
                .await;
                // A start may change service state even if the caller sees a timeout.
                *self.services.lock().await = None;
                self.backend_cache.invalidate();
                result.map_err(|_| Error::Protocol("service startup timed out"))??;
                Ok(json!({"requested":name}))
            }
            _ => Err(Error::Protocol("unknown node method")),
        }
    }
    async fn integration_health(&self, refresh: bool, config: &Config) -> Value {
        let requested_at = Instant::now();
        let identity = config
            .public_configuration()
            .map(|value| value.to_string())
            .unwrap_or_default();
        let mut cache = self.integration_health.lock().await;
        if let Some((at, previous, value)) = &*cache
            && previous == &identity
            && (*at >= requested_at || (!refresh && at.elapsed() < SERVICE_CACHE_TTL))
        {
            return value.clone();
        }
        let value = configuration::probe(config).await;
        *cache = Some((Instant::now(), identity, value.clone()));
        value
    }

    async fn services(&self, refresh: bool, config: &Config) -> Vec<Value> {
        // Hold this lock across the bounded probe so concurrent panels/MCP clients
        // share one inspection instead of spawning duplicate systemctl processes.
        let requested_at = Instant::now();
        let identity = json!([config.systemctl, config.launchctl, config.services]).to_string();
        let mut cache = self.services.lock().await;
        if let Some((at, previous, services)) = &*cache
            && previous == &identity
            && (*at >= requested_at || (!refresh && at.elapsed() < SERVICE_CACHE_TTL))
        {
            return services.clone();
        }
        let services = self.inspect_services(config).await;
        *cache = Some((Instant::now(), identity, services.clone()));
        services
    }

    async fn inspect_services(&self, config: &Config) -> Vec<Value> {
        if let Some(control) = &config.launchctl {
            return launchd::inspect(control, &config.services).await;
        }
        if config.services.is_empty() {
            return vec![];
        }
        let mut c = Command::new(&config.systemctl);
        c.args(["--user", "show"]);
        c.args(config.services.iter().map(|service| &service.unit));
        c.args([
            "--property=Id",
            "--property=Names",
            "--property=ActiveState",
            "--property=MainPID",
        ]);
        let result = bounded_output_with_timeout(c, SERVICE_TIMEOUT).await;
        match result {
            Ok(bytes) => {
                let text = String::from_utf8_lossy(&bytes);
                config
                    .services
                    .iter()
                    .map(|service| {
                        let block = text.split("\n\n").find(|block| {
                            block.lines().any(|line| {
                                line.strip_prefix("Id=") == Some(service.unit.as_str())
                                    || line.strip_prefix("Names=").is_some_and(|names| {
                                        names.split_whitespace().any(|name| name == service.unit)
                                    })
                            })
                        });
                        match block {
                            Some(block) => {
                                let field = |key: &str| {
                                    block
                                        .lines()
                                        .find_map(|l| l.strip_prefix(key))
                                        .unwrap_or("")
                                };
                                let mut value = service_state(service);
                                value["active"] = json!(field("ActiveState=") == "active");
                                value["pid"] = json!(field("MainPID=").parse::<u32>().unwrap_or(0));
                                if field("ActiveState=").is_empty() {
                                    value["error"] = json!("service state missing");
                                }
                                value
                            }
                            None => {
                                let mut value = service_state(service);
                                value["error"] = json!("service not returned by systemctl");
                                value
                            }
                        }
                    })
                    .collect()
            }
            Err(error) => config
                .services
                .iter()
                .map(|service| {
                    let mut value = service_state(service);
                    value["error"] = json!(error.to_string());
                    value
                })
                .collect(),
        }
    }
}
fn service_state(service: &Service) -> Value {
    json!({"name":service.name,"unit":service.unit,"active":false,"pid":0,"ownership":if service.external{"external"}else{"kite"}})
}
fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|meta| meta.is_file() && (meta.permissions().mode() & 0o111 != 0))
}

fn is_herdr_core_name(path: &Path) -> bool {
    matches!(
        path.file_name().and_then(|n| n.to_str()),
        Some("herdr-core" | "hc")
    )
}

fn matches_herdr_core_version(first_line: &str) -> bool {
    let trimmed = first_line.trim();
    for prefix in ["hc ", "herdr-core ", "herdr_core "] {
        if let Some(rest) = trimmed.strip_prefix(prefix)
            && rest.as_bytes().first().is_some_and(u8::is_ascii_digit)
        {
            return true;
        }
    }
    false
}

/// Verify that a candidate `hc` / `herdr-core` binary is genuinely herdr-core (and not
/// an unrelated `hc` such as `herbstluftwm`), caching by `(canonical_path, len, mtime)`.
fn is_verified_herdr_core(canon: &Path) -> bool {
    use std::{
        collections::HashMap,
        sync::{Mutex as StdMutex, OnceLock},
        time::UNIX_EPOCH,
    };
    type CacheKey = (PathBuf, u64, u128);
    static CACHE: OnceLock<StdMutex<HashMap<CacheKey, bool>>> = OnceLock::new();

    let Ok(meta) = fs::metadata(canon) else {
        return false;
    };
    if !meta.is_file() || (meta.permissions().mode() & 0o111 == 0) {
        return false;
    }
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let key = (canon.to_path_buf(), meta.len(), mtime);
    let cache = CACHE.get_or_init(|| StdMutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock()
        && let Some(&cached) = guard.get(&key)
    {
        return cached;
    }
    let verified = std::process::Command::new(canon)
        .arg("--version")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|out| out.status.success())
        .and_then(|out| {
            String::from_utf8_lossy(&out.stdout)
                .lines()
                .next()
                .map(matches_herdr_core_version)
        })
        .unwrap_or(false);
    if let Ok(mut guard) = cache.lock() {
        if guard.len() > 64 {
            guard.clear();
        }
        guard.insert(key, verified);
    }
    verified
}

fn trusted_hc_candidates(config: &Config) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut push_unique = |path: &Path| {
        if is_executable_file(path)
            && let Ok(canon) = fs::canonicalize(path)
            && !found.contains(&canon)
            && is_verified_herdr_core(&canon)
        {
            found.push(canon);
        }
    };
    if config.terminal_path.is_absolute() && is_herdr_core_name(&config.terminal_path) {
        push_unique(&config.terminal_path);
    }
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Some(path_var) = config.environment.get("PATH") {
        dirs.extend(std::env::split_paths(path_var).filter(|dir| !dir.as_os_str().is_empty()));
    } else {
        if let Some(path_var) = std::env::var_os("PATH") {
            dirs.extend(std::env::split_paths(&path_var).filter(|dir| !dir.as_os_str().is_empty()));
        }
        if let Some(home) = std::env::var_os("HOME") {
            let home = PathBuf::from(home);
            dirs.push(home.join(".local/bin"));
            dirs.push(home.join(".cargo/bin"));
        }
        dirs.push(PathBuf::from("/usr/local/bin"));
        dirs.push(PathBuf::from("/usr/bin"));
    }
    // Respect PATH directory precedence while preferring `herdr-core` over `hc` in each directory.
    for dir in &dirs {
        for binary_name in ["herdr-core", "hc"] {
            push_unique(&dir.join(binary_name));
        }
    }
    found
}

fn resolve_trusted_hc(config: &Config) -> Option<PathBuf> {
    trusted_hc_candidates(config).into_iter().next()
}

pub(super) fn detect_terminal_backend(config: &Config) -> &'static str {
    if config.terminal_path.as_os_str().is_empty() || config.terminal_path.as_os_str() == "none" {
        return "none";
    }
    if is_herdr_core_name(&config.terminal_path) {
        return if fs::canonicalize(&config.terminal_path)
            .ok()
            .is_some_and(|canon| is_verified_herdr_core(&canon))
        {
            "herdr_core"
        } else {
            "none"
        };
    }
    if resolve_trusted_hc(config).is_some() {
        return "herdr_core";
    }
    "none"
}

pub(super) fn effective_terminal_path(config: &Config) -> String {
    match detect_terminal_backend(config) {
        "herdr_core" => resolve_trusted_hc(config)
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|| "none".into()),
        _ => "none".into(),
    }
}

fn is_allowed_terminal_path(config: &Config, arg: &str) -> bool {
    if arg.is_empty() || arg == "none" {
        return true;
    }
    let Ok(requested) = fs::canonicalize(arg) else {
        return false;
    };
    trusted_hc_candidates(config).contains(&requested)
}

fn wakes_lifecycle(request: &NodeRequest) -> bool {
    request.method == "backend"
        && request.args.first().is_some_and(|action| {
            matches!(
                action.as_str(),
                "catalog-write"
                    | "catalog-archive"
                    | "session-create-open"
                    | "session-delete"
                    | "session-archive-release"
            )
        })
}

fn wakes_notifications(request: &NodeRequest) -> bool {
    request.method == "backend"
        && request.args.first().is_some_and(|action| {
            matches!(
                action.as_str(),
                "catalog-write"
                    | "catalog-archive"
                    | "session-open"
                    | "session-create-open"
                    | "session-delete"
                    | "session-archive-release"
                    | "ensure"
                    | "bind"
                    | "proxy"
            )
        })
}

fn validate_args(config: &Config, request: &NodeRequest) -> Result<()> {
    if request.args.len() > 32
        || request.args.iter().map(String::len).sum::<usize>() > 8192
        || request.args.iter().any(|s| s.contains('\0'))
    {
        return Err(Error::Protocol("invalid argument size"));
    }
    if request.method == "backend" {
        if !matches!(
            request.args.first().map(String::as_str),
            Some(
                "ensure"
                    | "proxy"
                    | "upload"
                    | "bind"
                    | "identity"
                    | "history"
                    | "catalog-read"
                    | "catalog-watch"
                    | "catalog-note"
                    | "catalog-rename"
                    | "catalog-archive"
                    | "catalog-write"
                    | "session-open"
                    | "session-create-open"
                    | "session-delete"
                    | "session-archive-release"
                    | "session-handoff-brief"
                    | "session-facts"
                    | "image-read"
                    | "attachment-read"
                    | "attachment-thumbnail"
                    | "harness-scan"
                    | "antigravity-swarm"
                    | "antigravity-swarm-member"
            )
        ) {
            return Err(Error::Protocol("backend action denied"));
        }
        let mut seen_cwd = false;
        let mut i = 1;
        while i < request.args.len() {
            let flag = request.args[i].as_str();
            if flag == "--compressed"
                || (flag == "--lazy-tool-details" && request.args[0].as_str() == "history")
            {
                i += 1;
                continue;
            }
            if !matches!(
                flag,
                "--pane"
                    | "--terminal-path"
                    | "--thread"
                    | "--file"
                    | "--history-window"
                    | "--history-anchor"
                    | "--cwd"
                    | "--known-controls"
                    | "--before"
                    | "--after"
                    | "--id"
                    | "--archived"
                    | "--session"
                    | "--handoff-json"
                    | "--name"
                    | "--size"
                    | "--sha256"
                    | "--provider"
            ) || i + 1 >= request.args.len()
            {
                return Err(Error::Protocol("backend option denied"));
            }
            if flag == "--archived" {
                let value = request.args[i + 1].as_str();
                if request.args[0].as_str() != "catalog-archive"
                    || !matches!(value, "true" | "false")
                {
                    return Err(Error::Protocol("invalid archived flag"));
                }
            }
            if flag == "--history-anchor" {
                let anchor = &request.args[i + 1];
                if request.args[0].as_str() != "history"
                    || anchor.len() != 64
                    || !anchor.bytes().all(|b| b.is_ascii_hexdigit())
                {
                    return Err(Error::Protocol("invalid history anchor"));
                }
            }
            if flag == "--cwd" {
                if request.args.first().map(String::as_str) != Some("history") {
                    return Err(Error::Protocol("backend option denied"));
                }
                let cwd = &request.args[i + 1];
                if seen_cwd
                    || !cwd.starts_with('/')
                    || cwd.len() > 4096
                    || cwd.chars().any(char::is_control)
                {
                    return Err(Error::Protocol("invalid history cwd"));
                }
                seen_cwd = true;
            }
            if flag == "--provider"
                && (request.args.first().map(String::as_str) != Some("history")
                    || !kite_agent::providers::registered(&request.args[i + 1]))
            {
                return Err(Error::Protocol("invalid history provider"));
            }
            if flag == "--session"
                && request.args.first().map(String::as_str) != Some("session-handoff-brief")
            {
                return Err(Error::Protocol("backend option denied"));
            }
            if flag == "--handoff-json"
                && request.args.first().map(String::as_str) != Some("session-open")
            {
                return Err(Error::Protocol("backend option denied"));
            }
            if flag == "--terminal-path" && !is_allowed_terminal_path(config, &request.args[i + 1])
            {
                return Err(Error::Protocol("unconfigured terminal binary"));
            }
            i += 2;
        }
    } else if request.method == "terminal-api" {
        if request.args.len() != 2
            || request.args[0] != "--terminal-path"
            || !is_allowed_terminal_path(config, &request.args[1])
        {
            return Err(Error::Protocol("unconfigured terminal binary"));
        }
    } else {
        return Err(Error::Protocol("invalid bridge method"));
    }
    Ok(())
}
async fn bounded_output(command: Command) -> Result<Vec<u8>> {
    bounded_output_with_timeout(command, Duration::from_secs(15)).await
}
async fn bounded_output_with_timeout(mut command: Command, timeout: Duration) -> Result<Vec<u8>> {
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    tokio::time::timeout(timeout, async {
        let mut child = command.spawn()?;
        let mut bytes = vec![];
        child
            .stdout
            .take()
            .ok_or(Error::Protocol("missing stdout"))?
            .take(4 * 1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .await?;
        if bytes.len() > 4 * 1024 * 1024 {
            return Err(Error::Protocol("process output too large"));
        }
        let status = child.wait().await?;
        if !status.success() {
            return Err(Error::Remote(format!("process exit {:?}", status.code())));
        }
        Ok(bytes)
    })
    .await
    .map_err(|_| Error::Protocol("process timed out"))?
}

#[cfg(test)]
mod history_ssh;

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn backend_argument_values_cannot_become_global_socket_options() {
        let mut args = vec![
            "backend".into(),
            "upload".into(),
            "--name".into(),
            "--socket".into(),
        ];
        assert!(leading_option(&mut args, "--socket").unwrap().is_none());
        assert_eq!(args[3], "--socket");
        let mut args = vec![
            "--socket".into(),
            "/private/node.sock".into(),
            "status".into(),
        ];
        assert_eq!(
            leading_option(&mut args, "--socket").unwrap().as_deref(),
            Some("/private/node.sock")
        );
        assert_eq!(args, ["status"]);
    }
    #[test]
    fn harness_configuration_accepts_opt_in_environment_without_opening_other_keys() {
        let root = tempfile::tempdir().unwrap();
        let mut value = config(root.path());
        for (key, content) in [
            ("KITE_ENABLE_PLY", "1"),
            (
                "KITE_PLY_COMMAND",
                r#"["/usr/bin/ply","mcp","--host-chat"]"#,
            ),
            ("KITE_PLY_PROVIDER", "xiaomi-token-plan-cn"),
            ("KITE_PLY_MODEL", "mimo-v2.6-pro"),
            ("KITE_PLY_HEALTH_URL", "https://example.test/v1/models"),
            ("KITE_ENABLE_ANTIGRAVITY", "1"),
            ("KITE_ANTIGRAVITY_COMMAND", r#"["/usr/bin/agy","acp"]"#),
            ("KITE_ENABLE_PI", "1"),
            ("KITE_PI_COMMAND", r#"["/usr/bin/pi","--mode","rpc"]"#),
            ("KITE_PI_PROVIDER", "google-ai-ultra"),
            ("KITE_PI_MODEL", "google-ai-ultra/gemini-4-neon"),
            ("PI_CODING_AGENT_DIR", "/tmp/pi-agent"),
            ("GEMINI_API_KEY", "test-fixture"),
            ("AGY_ADC_AUTH", "true"),
            ("OPENAI_API_KEY", "test-openai"),
            ("ANTHROPIC_API_KEY", "test-anthropic"),
        ] {
            value.environment.insert(key.into(), content.into());
        }
        value.validate().unwrap();
        value
            .environment
            .insert("NODE_OPTIONS".into(), "unrelated".into());
        assert!(matches!(
            value.validate(),
            Err(Error::Config("unsupported environment key"))
        ));
    }

    pub(super) fn config(root: &Path) -> Config {
        Config {
            configuration_version: 0,
            node_id: "controlled-node".into(),
            machine: "fixture".into(),
            socket: root.join("node/host.sock"),
            backend: root.join("adapter.py"),
            terminal_path: PathBuf::from("/bin/sh"),
            bun: PathBuf::from("/usr/bin/python3"),
            systemctl: PathBuf::from("/usr/bin/false"),
            launchctl: None,
            agent_memory_limit_bytes: crate::resources::DEFAULT_AGENT_MEMORY_LIMIT,
            source_path: None,
            push_service_account: None,
            services: vec![],
            sunshine: None,
            environment: BTreeMap::new(),
        }
    }
    #[test]
    fn untrusted_bridge_requests_cannot_choose_executables_or_options() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        for args in [
            vec!["shell"],
            vec!["history", "--exec", "bad"],
            vec!["proxy", "--terminal-path", "/bin/ls"],
        ] {
            let request = NodeRequest {
                method: "backend".into(),
                args: args.into_iter().map(String::from).collect(),
                params: json!({}),
            };
            assert!(validate_args(&c, &request).is_err());
        }
        let request = NodeRequest {
            method: "backend".into(),
            args: vec![
                "history".into(),
                "--file".into(),
                "/a path/with 'quotes'".into(),
                "--compressed".into(),
            ],
            params: json!({}),
        };
        validate_args(&c, &request).unwrap();
    }
    #[test]
    fn history_provider_is_allowed_only_for_the_known_history_readers() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        for provider in ["codex", "claude", "antigravity", "pi", "dsh", "ply"] {
            validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "history".into(),
                        "--provider".into(),
                        provider.into(),
                        "--thread".into(),
                        "12345678-1234-1234-1234-123456789abc".into(),
                    ],
                    params: json!({}),
                },
            )
            .unwrap();
        }
        let digest = "a".repeat(64);
        for args in [
            vec!["history", "--provider", "unknown"],
            vec!["upload", "--provider", "claude"],
            vec!["history", "--provider"],
            vec!["catalog-read", "--history-anchor", &digest],
            vec!["history", "--history-anchor", "invalid"],
            vec![
                "harness-history",
                "--thread",
                "12345678-1234-1234-1234-123456789abc",
            ],
        ] {
            assert!(
                validate_args(
                    &c,
                    &NodeRequest {
                        method: "backend".into(),
                        args: args.into_iter().map(str::to_owned).collect(),
                        params: json!({}),
                    }
                )
                .is_err()
            );
        }
    }
    #[test]
    fn history_cwd_is_validated_and_restricted_to_history_requests() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        let max_cwd = format!("/{}", "a".repeat(4095));
        assert_eq!(max_cwd.len(), 4096);
        let anchor = "a".repeat(64);
        let controls = "b".repeat(64);

        for cwd in [
            "/",
            "/Users/foo/workspace/Kite",
            "/Users/foo/My Project",
            "/Users/foo/My Project ",
            "/Users/foo/工作区 🚀/Kite",
            max_cwd.as_str(),
        ] {
            validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "history".into(),
                        "--provider".into(),
                        "claude".into(),
                        "--thread".into(),
                        "12345678-1234-1234-1234-123456789abc".into(),
                        "--cwd".into(),
                        cwd.into(),
                        "--history-window".into(),
                        "1:2:3:3".into(),
                        "--lazy-tool-details".into(),
                        "--history-anchor".into(),
                        anchor.clone(),
                        "--known-controls".into(),
                        controls.clone(),
                        "--name".into(),
                        "1:2:3:4:media-v3".into(),
                    ],
                    params: json!({}),
                },
            )
            .unwrap();
        }

        // Non-history actions and missing value are denied as backend options.
        for args in [
            vec!["catalog-read", "--cwd", "/Users/foo/workspace"],
            vec!["upload", "--cwd", "/Users/foo/workspace"],
            vec![
                "session-open",
                "--id",
                "abc",
                "--cwd",
                "/Users/foo/workspace",
            ],
            vec![
                "antigravity-swarm",
                "--thread",
                "12345678-1234-1234-1234-123456789abc",
                "--cwd",
                "/Users/foo/workspace",
            ],
            vec![
                "history",
                "--provider",
                "claude",
                "--thread",
                "12345678-1234-1234-1234-123456789abc",
                "--cwd",
            ],
        ] {
            let err = validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: args.into_iter().map(str::to_owned).collect(),
                    params: json!({}),
                },
            )
            .unwrap_err();
            assert!(
                matches!(err, Error::Protocol("backend option denied")),
                "unexpected error: {err}"
            );
        }

        // Invalid cwd values and duplicate --cwd are rejected with invalid history cwd.
        let oversized = format!("/{}", "a".repeat(4096));
        assert_eq!(oversized.len(), 4097);
        for bad_cwd in [
            "",
            "   ",
            "relative/path",
            "../escape",
            "--file",
            " /Users/foo",
            oversized.as_str(),
            "/Users/foo\nbar",
            "/Users/foo\rbar",
            "/Users/foo\tbar",
            "/Users/foo\x1bbar",
            "/Users/foo\x7fbar",
        ] {
            let err = validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "history".into(),
                        "--provider".into(),
                        "claude".into(),
                        "--thread".into(),
                        "12345678-1234-1234-1234-123456789abc".into(),
                        "--cwd".into(),
                        bad_cwd.into(),
                    ],
                    params: json!({}),
                },
            )
            .unwrap_err();
            assert!(
                matches!(err, Error::Protocol("invalid history cwd")),
                "unexpected error for {bad_cwd:?}: {err}"
            );
        }

        let dup_err = validate_args(
            &c,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "history".into(),
                    "--provider".into(),
                    "claude".into(),
                    "--thread".into(),
                    "12345678-1234-1234-1234-123456789abc".into(),
                    "--cwd".into(),
                    "/Users/foo/a".into(),
                    "--cwd".into(),
                    "/Users/foo/b".into(),
                ],
                params: json!({}),
            },
        )
        .unwrap_err();
        assert!(matches!(dup_err, Error::Protocol("invalid history cwd")));

        // Embedded NUL is rejected at argument framing level before option checks.
        let nul_err = validate_args(
            &c,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "history".into(),
                    "--provider".into(),
                    "claude".into(),
                    "--thread".into(),
                    "12345678-1234-1234-1234-123456789abc".into(),
                    "--cwd".into(),
                    "/Users/foo\0bar".into(),
                ],
                params: json!({}),
            },
        )
        .unwrap_err();
        assert!(matches!(nul_err, Error::Protocol("invalid argument size")));
    }

    #[tokio::test]
    async fn history_cwd_crosses_the_real_node_socket_and_passes_cwd_to_backend() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        let path = c.socket.clone();
        let backend = c.backend.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Only this owned adapter fixture is replaced; no production node is used.
        fs::write(
            &backend,
            "import json, sys\nprint(json.dumps(sys.argv[1:]))\n",
        )
        .unwrap();

        let cwd = "/Users/foo/My Project/工作区 ";
        let stream = UnixStream::connect(&path).await.unwrap();
        let (read, mut write) = stream.into_split();
        let request = NodeRequest {
            method: "backend".into(),
            args: vec![
                "history".into(),
                "--provider".into(),
                "claude".into(),
                "--thread".into(),
                "owned-thread".into(),
                "--cwd".into(),
                cwd.into(),
            ],
            params: json!({}),
        };
        json_line(&mut write, &request).await.unwrap();
        let mut read = tokio::io::BufReader::new(read);
        assert_eq!(read_json(&mut read).await.unwrap()["ok"], true);
        wire::write(&mut write, wire::EOF, &[]).await.unwrap();
        let mut stdout = Vec::new();
        loop {
            let (kind, data) = wire::read(&mut read).await.unwrap().unwrap();
            match kind {
                wire::OUTPUT => stdout.extend_from_slice(&data),
                wire::EXIT => {
                    assert_eq!(data, 0_i32.to_be_bytes());
                    break;
                }
                _ => panic!("unexpected history frame"),
            }
        }
        let echoed: Vec<String> = serde_json::from_slice(&stdout).unwrap();
        assert_eq!(
            echoed,
            vec![
                "history",
                "--provider",
                "claude",
                "--thread",
                "owned-thread",
                "--cwd",
                cwd
            ]
        );

        // Rejected --cwd requests fail closed at the node socket boundary.
        for bad_args in [
            vec!["catalog-read", "--cwd", "/Users/foo/My Project"],
            vec![
                "history",
                "--provider",
                "claude",
                "--thread",
                "owned-thread",
                "--cwd",
                "relative/path",
            ],
        ] {
            let stream = UnixStream::connect(&path).await.unwrap();
            let (read, mut write) = stream.into_split();
            json_line(
                &mut write,
                &NodeRequest {
                    method: "backend".into(),
                    args: bad_args.into_iter().map(str::to_owned).collect(),
                    params: json!({}),
                },
            )
            .await
            .unwrap();
            let mut read = tokio::io::BufReader::new(read);
            let reply = read_json(&mut read).await.unwrap();
            assert_eq!(reply["ok"], false);
        }

        task.abort();
        let _ = task.await;
    }
    #[test]
    fn session_deletion_facts_and_image_downloads_are_allowed_through_the_host_bridge() {
        let root = tempfile::tempdir().unwrap();
        let config = config(root.path());
        for args in [
            vec![
                "session-delete".into(),
                "--id".into(),
                "a".repeat(32),
                "--terminal-path".into(),
                "none".into(),
            ],
            vec![
                "session-archive-release".into(),
                "--id".into(),
                "a".repeat(32),
                "--terminal-path".into(),
                "none".into(),
            ],
            vec![
                "session-facts".into(),
                "--terminal-path".into(),
                "none".into(),
            ],
            vec!["image-read".into(), "--id".into(), "a".repeat(64)],
            vec!["attachment-read".into(), "--id".into(), "b".repeat(32)],
        ] {
            validate_args(
                &config,
                &NodeRequest {
                    method: "backend".into(),
                    args,
                    params: json!({}),
                },
            )
            .unwrap();
        }
    }

    #[tokio::test]
    async fn image_download_crosses_the_real_node_socket_as_complete_binary_frames() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        let path = c.socket.clone();
        let backend = c.backend.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Only this owned adapter fixture is replaced; no production node is used.
        fs::write(
            &backend,
            "import sys\nsys.stdout.buffer.write(b'\\x89PNG\\r\\n\\x1a\\n' + bytes(6*1024*1024))\n",
        )
        .unwrap();
        let stream = UnixStream::connect(&path).await.unwrap();
        let (read, mut write) = stream.into_split();
        let request = NodeRequest {
            method: "backend".into(),
            args: vec!["image-read".into(), "--id".into(), "a".repeat(64)],
            params: json!({}),
        };
        json_line(&mut write, &request).await.unwrap();
        let mut read = tokio::io::BufReader::new(read);
        assert_eq!(read_json(&mut read).await.unwrap()["ok"], true);
        wire::write(&mut write, wire::EOF, &[]).await.unwrap();
        let mut bytes = Vec::new();
        loop {
            let (kind, data) = wire::read(&mut read).await.unwrap().unwrap();
            match kind {
                wire::OUTPUT => bytes.extend_from_slice(&data),
                wire::EXIT => {
                    assert_eq!(data, 0_i32.to_be_bytes());
                    break;
                }
                _ => panic!("unexpected image frame"),
            }
        }
        assert_eq!(bytes.len(), 6 * 1024 * 1024 + 8);
        assert_eq!(&bytes[..8], b"\x89PNG\r\n\x1a\n");
        assert!(bytes[8..].iter().all(|b| *b == 0));
        task.abort();
        let _ = task.await;
    }

    #[test]
    fn session_facts_does_not_wake_lifecycle_while_mutations_do() {
        let req = |action: &str| NodeRequest {
            method: "backend".into(),
            args: vec![action.into()],
            params: json!({}),
        };
        assert!(!wakes_lifecycle(&req("session-facts")));
        assert!(!wakes_lifecycle(&req("catalog-read")));
        assert!(!wakes_lifecycle(&req("harness-scan")));
        assert!(wakes_lifecycle(&req("catalog-write")));
        assert!(wakes_lifecycle(&req("catalog-archive")));
        assert!(wakes_lifecycle(&req("session-delete")));
        assert!(wakes_lifecycle(&req("session-archive-release")));
        assert!(wakes_notifications(&req("catalog-archive")));
        assert!(wakes_notifications(&req("session-open")));
        assert!(wakes_notifications(&req("proxy")));
        assert!(!wakes_notifications(&req("session-facts")));

        let root = tempfile::tempdir().unwrap();
        let cfg = config(root.path());
        let id = "a".repeat(32);
        let ok_archive = NodeRequest {
            method: "backend".into(),
            args: vec![
                "catalog-archive".into(),
                "--id".into(),
                id.clone(),
                "--archived".into(),
                "true".into(),
            ],
            params: json!({}),
        };
        assert!(validate_args(&cfg, &ok_archive).is_ok());
        let ok_unarchive = NodeRequest {
            method: "backend".into(),
            args: vec![
                "catalog-archive".into(),
                "--id".into(),
                id.clone(),
                "--archived".into(),
                "false".into(),
            ],
            params: json!({}),
        };
        assert!(validate_args(&cfg, &ok_unarchive).is_ok());
        let bad_flag = NodeRequest {
            method: "backend".into(),
            args: vec![
                "catalog-archive".into(),
                "--id".into(),
                id.clone(),
                "--archived".into(),
                "maybe".into(),
            ],
            params: json!({}),
        };
        assert!(validate_args(&cfg, &bad_flag).is_err());
        let wrong_action = NodeRequest {
            method: "backend".into(),
            args: vec![
                "catalog-rename".into(),
                "--id".into(),
                id,
                "--archived".into(),
                "true".into(),
            ],
            params: json!({}),
        };
        assert!(validate_args(&cfg, &wrong_action).is_err());
    }

    #[tokio::test]
    async fn cached_readonly_backend_requests_coalesce_and_invalidate_over_real_socket() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg = config(root.path());
        cfg.bun = PathBuf::from("/usr/bin/python3");
        let path = cfg.socket.clone();
        let backend = cfg.backend.clone();
        let counter_file = root.path().join("invocations.log");
        let state_file = root.path().join("catalog-version.txt");
        fs::write(&state_file, "v1").unwrap();
        let task = tokio::spawn(serve(cfg));
        for _ in 0..80 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Only this owned adapter fixture is replaced; no production node is used.
        fs::write(
            &backend,
            format!(
                concat!(
                    "import json, sys, time\n",
                    "from pathlib import Path\n",
                    "action = sys.argv[1]\n",
                    "if action in ('catalog-read', 'harness-scan', 'session-facts', 'catalog-write'):\n",
                    "    with open({counter:?}, 'a') as f:\n",
                    "        f.write(action + '\\n')\n",
                    "    if action == 'harness-scan':\n",
                    "        time.sleep(0.05)\n",
                    "        print(json.dumps({{'providers': [{{'id': 'codex'}}], 'agents': []}}))\n",
                    "    elif action == 'catalog-read':\n",
                    "        v = Path({state:?}).read_text().strip()\n",
                    "        print(json.dumps({{'version': v, 'sessions': []}}))\n",
                    "    elif action == 'session-facts':\n",
                    "        print(json.dumps({{'facts': []}}))\n",
                    "    elif action == 'catalog-write':\n",
                    "        _ = sys.stdin.read()\n",
                    "        Path({state:?}).write_text('v2')\n",
                    "        print(json.dumps({{'version': 'v2', 'sessions': []}}))\n",
                    "else:\n",
                    "    print(json.dumps({{'facts': []}}))\n"
                ),
                counter = counter_file.to_string_lossy(),
                state = state_file.to_string_lossy(),
            ),
        )
        .unwrap();

        let call_backend = |socket: PathBuf, args: Vec<String>, stdin_bytes: Vec<u8>| async move {
            let stream = UnixStream::connect(&socket).await.unwrap();
            let (read, mut write) = stream.into_split();
            let request = NodeRequest {
                method: "backend".into(),
                args,
                params: json!({}),
            };
            json_line(&mut write, &request).await.unwrap();
            let mut read = tokio::io::BufReader::new(read);
            assert_eq!(read_json(&mut read).await.unwrap()["ok"], true);
            if !stdin_bytes.is_empty() {
                wire::write(&mut write, wire::INPUT, &stdin_bytes)
                    .await
                    .unwrap();
            }
            wire::write(&mut write, wire::EOF, &[]).await.unwrap();
            let mut out = Vec::new();
            let mut err = Vec::new();
            loop {
                let (kind, data) = wire::read(&mut read).await.unwrap().unwrap();
                match kind {
                    wire::OUTPUT => out.extend_from_slice(&data),
                    wire::STDERR => err.extend_from_slice(&data),
                    wire::EXIT => {
                        assert_eq!(
                            data,
                            0_i32.to_be_bytes(),
                            "backend stderr: {}",
                            String::from_utf8_lossy(&err)
                        );
                        break;
                    }
                    _ => panic!("unexpected frame"),
                }
            }
            String::from_utf8(out).unwrap()
        };

        // 4 concurrent harness-scan requests should single-flight into 1 backend spawn.
        let mut joins = Vec::new();
        for _ in 0..4 {
            joins.push(tokio::spawn(call_backend(
                path.clone(),
                vec!["harness-scan".into()],
                Vec::new(),
            )));
        }
        for join in joins {
            let out = join.await.unwrap();
            assert!(out.contains("\"codex\""));
        }

        // Two sequential catalog-read calls should hit cache on the second call.
        let r1 = call_backend(path.clone(), vec!["catalog-read".into()], Vec::new()).await;
        let r2 = call_backend(path.clone(), vec!["catalog-read".into()], Vec::new()).await;
        assert!(r1.contains("\"v1\""));
        assert_eq!(r1, r2);

        // Mutating catalog-write invalidates cache so next catalog-read sees v2.
        let w = call_backend(path.clone(), vec!["catalog-write".into()], b"{}".to_vec()).await;
        assert!(w.contains("\"v2\""));
        let r3 = call_backend(path.clone(), vec!["catalog-read".into()], Vec::new()).await;
        assert!(r3.contains("\"v2\""));

        let invocations: Vec<String> = fs::read_to_string(&counter_file)
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect();
        assert_eq!(
            invocations
                .iter()
                .filter(|a| a.as_str() == "harness-scan")
                .count(),
            1
        );
        assert_eq!(
            invocations
                .iter()
                .filter(|a| a.as_str() == "catalog-read")
                .count(),
            2
        );
        assert_eq!(
            invocations
                .iter()
                .filter(|a| a.as_str() == "catalog-write")
                .count(),
            1
        );

        task.abort();
        let _ = task.await;
    }

    #[tokio::test]
    async fn cached_backend_error_returns_structured_rejection_instead_of_dropping_socket() {
        let root = tempfile::tempdir().unwrap();
        let mut cfg = config(root.path());
        cfg.bun = PathBuf::from("/usr/bin/python3");
        let path = cfg.socket.clone();
        let backend = cfg.backend.clone();
        let task = tokio::spawn(serve(cfg));
        for _ in 0..80 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        fs::write(
            &backend,
            "import sys\nsys.stdout.buffer.write(b'x' * (5 * 1024 * 1024))\nsys.stdout.buffer.flush()\n",
        )
        .unwrap();

        let stream = UnixStream::connect(&path).await.unwrap();
        let (read, mut write) = stream.into_split();
        let request = NodeRequest {
            method: "backend".into(),
            args: vec!["catalog-read".into()],
            params: json!({}),
        };
        json_line(&mut write, &request).await.unwrap();
        let mut read = tokio::io::BufReader::new(read);
        let ack = read_json(&mut read).await.unwrap();
        assert_eq!(ack["ok"], false);
        assert!(
            ack["error"]
                .as_str()
                .is_some_and(|e| e.contains("process output too large")),
            "unexpected ack: {ack}"
        );

        task.abort();
        let _ = task.await;
    }

    #[test]
    fn service_units_and_environment_are_declarative() {
        let root = tempfile::tempdir().unwrap();
        let mut c = config(root.path());
        c.services.push(Service {
            name: "bad".into(),
            unit: "--host=remote.service".into(),
            external: true,
        });
        assert!(c.validate().is_err());
        c.services.clear();
        c.environment
            .insert("LD_PRELOAD".into(), "untrusted".into());
        assert!(c.validate().is_err());
    }
    #[tokio::test]
    async fn status_health_tracks_a_stopped_service_and_its_recovery() {
        let root = tempfile::tempdir().unwrap();
        let mut c = config(root.path());
        c.services = ["Worker", "Sunshine"]
            .into_iter()
            .map(|name| Service {
                name: name.into(),
                unit: format!("{name}.service"),
                external: true,
            })
            .collect();
        c.systemctl = root.path().join("systemctl");
        fs::write(
            &c.systemctl,
            b"#!/usr/bin/python3\nimport sys\nfrom pathlib import Path\nroot = Path(__file__).parent\nwith (root/'calls').open('a') as calls: calls.write('probe\\n')\nfor unit in sys.argv[3:]:\n if unit.startswith('--'): continue\n active = unit == 'Worker.service' or (root/'recovered').exists()\n print('Id=' + unit)\n print('ActiveState=' + ('active' if active else 'inactive'))\n print('MainPID=' + ('123' if active else '0'))\n print()\n",
        )
        .unwrap();
        fs::set_permissions(&c.systemctl, fs::Permissions::from_mode(0o700)).unwrap();
        let path = c.socket.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let status = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(status["health"], "degraded");
        assert_eq!(status["services"][0]["active"], true);
        assert_eq!(status["services"][1]["active"], false);
        let (one, two) = tokio::join!(
            rpc(&path, NodeRequest::new("status")),
            rpc(&path, NodeRequest::new("status"))
        );
        assert_eq!(one.unwrap()["health"], "degraded");
        assert_eq!(two.unwrap()["health"], "degraded");
        assert_eq!(
            fs::read_to_string(root.path().join("calls"))
                .unwrap()
                .lines()
                .count(),
            1
        );
        fs::write(root.path().join("recovered"), b"").unwrap();
        let mut refresh = NodeRequest::new("status");
        refresh.params = json!({"refresh": true});
        let status = rpc(&path, refresh).await.unwrap();
        assert_eq!(status["health"], "ready");
        assert_eq!(status["services"][1]["active"], true);
        task.abort();
        let _ = task.await;
    }
    #[tokio::test]
    async fn slow_service_inspection_returns_unknown_before_the_status_deadline() {
        let root = tempfile::tempdir().unwrap();
        let mut c = config(root.path());
        c.services = vec![Service {
            name: "Slow".into(),
            unit: "slow.service".into(),
            external: true,
        }];
        c.systemctl = root.path().join("systemctl");
        fs::write(
            &c.systemctl,
            "#!/usr/bin/python3\nimport time\ntime.sleep(10)\n",
        )
        .unwrap();
        fs::set_permissions(&c.systemctl, fs::Permissions::from_mode(0o700)).unwrap();
        let path = c.socket.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let start = Instant::now();
        let mut refresh = NodeRequest::new("status");
        refresh.params = json!({"refresh": true});
        let (one, two) = tokio::join!(rpc(&path, refresh.clone()), rpc(&path, refresh));
        let status = one.unwrap();
        assert_eq!(two.unwrap()["health"], "degraded");
        assert!(start.elapsed() < STATUS_TIMEOUT);
        assert_eq!(status["health"], "degraded");
        assert!(
            status["services"][0]["error"]
                .as_str()
                .unwrap()
                .contains("timed out")
        );
        task.abort();
        let _ = task.await;
    }

    #[tokio::test]
    async fn service_start_invalidates_the_cache_and_resolves_unit_aliases() {
        let root = tempfile::tempdir().unwrap();
        let mut c = config(root.path());
        c.services = vec![Service {
            name: "Alias".into(),
            unit: "alias.service".into(),
            external: true,
        }];
        c.systemctl = root.path().join("systemctl");
        fs::write(&c.systemctl, "#!/usr/bin/python3\nimport sys\nfrom pathlib import Path\nstate=Path(__file__).with_name('active')\nif sys.argv[2]=='start': state.touch()\nelse: print('Id=real.service\\nNames=real.service alias.service\\nActiveState=' + ('active' if state.exists() else 'inactive') + '\\nMainPID=123\\n')\n").unwrap();
        fs::set_permissions(&c.systemctl, fs::Permissions::from_mode(0o700)).unwrap();
        let path = c.socket.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let before = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(before["health"], "degraded");
        assert!(before["services"][0].get("error").is_none());
        rpc(&path, NodeRequest::new("ensure")).await.unwrap();
        let after = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(after["health"], "ready");
        task.abort();
        let _ = task.await;
    }
    #[tokio::test]
    async fn private_socket_has_one_owner_and_recovers_after_listener_exit() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        let path = c.socket.clone();
        let first = tokio::spawn(serve(c.clone()));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let status = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(status["nodeId"], "controlled-node");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert!(matches!(
            serve(c.clone()).await,
            Err(Error::Config("node already running"))
        ));
        assert_eq!(
            rpc(&path, NodeRequest::new("status")).await.unwrap()["api"],
            API
        );
        first.abort();
        let _ = first.await;
        let mut second = tokio::spawn(serve(c));
        let recovered = tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if second.is_finished() {
                    panic!(
                        "replacement listener exited before readiness: {:?}",
                        (&mut second).await
                    );
                }
                if let Ok(status) = rpc(&path, NodeRequest::new("status")).await {
                    break status;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("replacement listener did not become ready");
        assert_eq!(recovered["api"], API);
        second.abort();
        let _ = second.await;
    }

    #[tokio::test]
    async fn desktop_handoff_and_zero_gms_push_work_over_the_real_node_socket() {
        let root = tempfile::tempdir().unwrap();
        let c = config(root.path());
        let path = c.socket.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Desktop handoff gracefully reports unavailable on macOS or when DISPLAY is unset on Linux
        let handoff = rpc(&path, NodeRequest::new("desktop-handoff"))
            .await
            .unwrap();
        let (expected_reason, expected_backend) = if cfg!(target_os = "macos") {
            ("agent_desktop_actions_unavailable_on_macos", "macos")
        } else {
            ("display_not_configured", "x11")
        };
        assert_eq!(handoff["available"], false);
        assert_eq!(handoff["reason"], expected_reason);
        assert_eq!(handoff["backend"], expected_backend);
        assert!(handoff["captured_ms"].as_i64().is_some_and(|v| v > 0));

        // Register zero-GMS ntfy channel over Tailscale HTTP without FCM service account
        let mut reg = NodeRequest::new("push-register");
        reg.params = json!({
            "device_id": "android-1",
            "host_id": "host-1",
            "channel": "ntfy",
            "endpoint": "http://100.68.139.34:8080/private-kite-topic"
        });
        let registered = rpc(&path, reg).await.unwrap();
        assert_eq!(registered["configured"], true);
        assert_eq!(registered["registered"], true);
        assert_eq!(registered["channel"], "ntfy");
        assert_eq!(registered["privacy_mode"], "generic");

        // Status reflects channel counts and never leaks endpoint/topic
        let status = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(status["desktopHandoffApi"], 1);
        assert_eq!(status["push"]["configured"], true);
        assert_eq!(status["push"]["fcm_configured"], false);
        assert_eq!(status["push"]["self_hosted_enabled"], true);
        assert_eq!(status["push"]["channels"]["ntfy"], 1);
        assert_eq!(status["push"]["devices"], 1);
        assert!(!status.to_string().contains("private-kite-topic"));

        task.abort();
        let _ = task.await;
    }

    #[tokio::test]
    async fn herdr_free_and_hc_bridge_arguments_work_and_status_exposes_wave2_capabilities() {
        let root = tempfile::tempdir().unwrap();
        let mut c = config(root.path());
        c.terminal_path = PathBuf::from("none");
        c.validate().unwrap();
        assert_eq!(detect_terminal_backend(&c), "none");
        assert_eq!(effective_terminal_path(&c), "none");

        // Herdr-free bridge accepts `--terminal-path none` and `--terminal-path ""` while still blocking untrusted paths
        for terminal_path_arg in ["none", ""] {
            validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "session-facts".into(),
                        "--terminal-path".into(),
                        terminal_path_arg.into(),
                    ],
                    params: json!({}),
                },
            )
            .unwrap();
        }
        assert!(
            validate_args(
                &c,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "session-facts".into(),
                        "--terminal-path".into(),
                        "/bin/ls".into()
                    ],
                    params: json!({}),
                },
            )
            .is_err()
        );

        // Trusted `hc` in configured PATH is accepted while untrusted `hc` outside PATH is rejected
        let trusted_bin = root.path().join("trusted-bin");
        let untrusted_bin = root.path().join("untrusted-bin");
        fs::create_dir_all(&trusted_bin).unwrap();
        fs::create_dir_all(&untrusted_bin).unwrap();
        let trusted_hc = trusted_bin.join("hc");
        let untrusted_hc = untrusted_bin.join("hc");
        fs::write(&trusted_hc, "#!/bin/sh\necho 'hc 0.1.23'\n").unwrap();
        fs::write(&untrusted_hc, "#!/bin/sh\necho 'hc 0.1.23'\n").unwrap();
        fs::set_permissions(&trusted_hc, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&untrusted_hc, fs::Permissions::from_mode(0o700)).unwrap();

        // Non-herdr-core `hc` (e.g. herbstluftwm) must NOT be misclassified as herdr_core!
        let foreign_bin = root.path().join("foreign-bin");
        fs::create_dir_all(&foreign_bin).unwrap();
        let foreign_hc = foreign_bin.join("hc");
        fs::write(&foreign_hc, "#!/bin/sh\necho 'herbstclient 0.9.5'\n").unwrap();
        fs::set_permissions(&foreign_hc, fs::Permissions::from_mode(0o700)).unwrap();
        let mut foreign_cfg = config(root.path());
        foreign_cfg.terminal_path = root.path().join("missing-herdr");
        foreign_cfg
            .environment
            .insert("PATH".into(), foreign_bin.to_string_lossy().into_owned());
        assert_eq!(detect_terminal_backend(&foreign_cfg), "none");
        assert!(
            validate_args(
                &foreign_cfg,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "session-facts".into(),
                        "--terminal-path".into(),
                        foreign_hc.to_string_lossy().into_owned(),
                    ],
                    params: json!({}),
                },
            )
            .is_err()
        );

        let mut hc_cfg = config(root.path());
        hc_cfg.terminal_path = root.path().join("missing-herdr");
        hc_cfg
            .environment
            .insert("PATH".into(), trusted_bin.to_string_lossy().into_owned());
        assert_eq!(detect_terminal_backend(&hc_cfg), "herdr_core");
        validate_args(
            &hc_cfg,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "session-facts".into(),
                    "--terminal-path".into(),
                    trusted_hc.to_string_lossy().into_owned(),
                ],
                params: json!({}),
            },
        )
        .unwrap();
        assert!(
            validate_args(
                &hc_cfg,
                &NodeRequest {
                    method: "backend".into(),
                    args: vec![
                        "session-facts".into(),
                        "--terminal-path".into(),
                        untrusted_hc.to_string_lossy().into_owned(),
                    ],
                    params: json!({}),
                },
            )
            .is_err()
        );

        // Live node socket exposes worktreeApi=1, terminalBackend="none", terminal.executable=null
        let path = c.socket.clone();
        let task = tokio::spawn(serve(c));
        for _ in 0..100 {
            if path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let status = rpc(&path, NodeRequest::new("status")).await.unwrap();
        assert_eq!(status["worktreeApi"], 1);
        assert_eq!(status["nativeProxyApi"], 1);
        assert_eq!(
            status["execHarnessApi"],
            if cfg!(target_os = "linux") { 1 } else { 0 }
        );
        assert_eq!(status["terminalBackend"], "none");
        assert_eq!(status["terminalBackends"], json!(["herdr_core", "none"]));
        assert_eq!(
            status["backendProtocol"],
            kite_agent::composer::BACKEND_PROTOCOL
        );
        assert_eq!(status["terminalBridgeApi"], 2);
        assert_eq!(status["configurationApi"], 2);
        assert!(status["configuration"]["terminal"]["executable"].is_null());
        // Cross-boundary check: Core parses live Herdr-free status cleanly.
        let saved_host = kite_store::Host {
            id: "host-1".into(),
            host: "127.0.0.1".into(),
            port: 22,
            username: "user".into(),
            terminal_path: Some("/old/herdr".into()),
            stream_host: None,
            sunshine_port: 47989,
        };
        let free_host = crate::core::configured_host(&saved_host, &status).unwrap();
        assert!(free_host.terminal_path.is_none());
        assert!(crate::core::is_terminal_disabled(&status));

        task.abort();
        let _ = task.await;

        // Live node socket with PATH-detected herdr_core advertises resolved hc path
        let hc_sock = root.path().join("hc-node/host.sock");
        hc_cfg.socket = hc_sock.clone();
        let hc_task = tokio::spawn(serve(hc_cfg.clone()));
        for _ in 0..100 {
            if hc_sock.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let hc_status = rpc(&hc_sock, NodeRequest::new("status")).await.unwrap();
        assert_eq!(hc_status["terminalBackend"], "herdr_core");
        let advertised = hc_status["configuration"]["terminal"]["executable"]
            .as_str()
            .expect("herdr_core should advertise resolved hc path");
        assert_eq!(
            PathBuf::from(advertised),
            fs::canonicalize(&trusted_hc).unwrap()
        );
        // Cross-boundary check: Core parses live herdr_core status cleanly.
        let core_hc_host = crate::core::configured_host(&saved_host, &hc_status).unwrap();
        assert_eq!(core_hc_host.terminal_path.as_deref(), Some(advertised));
        assert!(!crate::core::is_terminal_disabled(&hc_status));
        validate_args(
            &hc_cfg,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "session-facts".into(),
                    "--terminal-path".into(),
                    advertised.to_string(),
                ],
                params: json!({}),
            },
        )
        .unwrap();
        hc_task.abort();
        let _ = hc_task.await;

        // Earlier PATH directory `hc` takes precedence over a later directory's `herdr-core`
        let fallback_bin = root.path().join("fallback-bin");
        fs::create_dir_all(&fallback_bin).unwrap();
        let fallback_herdr_core = fallback_bin.join("herdr-core");
        fs::write(&fallback_herdr_core, "#!/bin/sh\necho 'hc 0.1.23'\n").unwrap();
        fs::set_permissions(&fallback_herdr_core, fs::Permissions::from_mode(0o700)).unwrap();
        let mut precedence_cfg = hc_cfg.clone();
        precedence_cfg.environment.insert(
            "PATH".into(),
            std::env::join_paths([&trusted_bin, &fallback_bin])
                .unwrap()
                .to_string_lossy()
                .into_owned(),
        );
        assert_eq!(
            PathBuf::from(effective_terminal_path(&precedence_cfg)),
            fs::canonicalize(&trusted_hc).unwrap()
        );

        // Official `herdr-core` binary name is also recognized and preferred over `hc` in the same dir
        let herdr_core_bin = trusted_bin.join("herdr-core");
        fs::write(&herdr_core_bin, "#!/bin/sh\necho 'hc 0.1.23'\n").unwrap();
        fs::set_permissions(&herdr_core_bin, fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(detect_terminal_backend(&hc_cfg), "herdr_core");
        assert_eq!(
            PathBuf::from(effective_terminal_path(&hc_cfg)),
            fs::canonicalize(&herdr_core_bin).unwrap()
        );
        validate_args(
            &hc_cfg,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "session-facts".into(),
                    "--terminal-path".into(),
                    herdr_core_bin.to_string_lossy().into_owned(),
                ],
                params: json!({}),
            },
        )
        .unwrap();
    }

    #[tokio::test]
    async fn session_create_open_allowlist_and_native_proxy_bypass_bun() {
        let root = tempfile::Builder::new()
            .prefix("kn-")
            .tempdir_in("/tmp")
            .unwrap_or_else(|_| tempfile::tempdir().unwrap());
        let state = root.path().join("node");
        fs::create_dir_all(&state).unwrap();
        fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();

        let thread = "11111111-2222-3333-4444-555555555555";
        let harness_root = root.path().join("harnesses");
        let thread_dir = harness_root.join(thread);
        fs::create_dir_all(&thread_dir).unwrap();
        fs::set_permissions(&harness_root, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&thread_dir, fs::Permissions::from_mode(0o700)).unwrap();
        let owner_sock = thread_dir.join("owner.sock");
        let listener = UnixListener::bind(&owner_sock).unwrap();
        fs::set_permissions(&owner_sock, fs::Permissions::from_mode(0o600)).unwrap();

        let owner_task = tokio::spawn(async move {
            let (mut conn, _) = listener.accept().await.unwrap();
            let query = |params: Value| {
                let listener = &listener;
                async move {
                    let (mut lookup, _) = listener.accept().await.unwrap();
                    let req = read_json(&mut BufReader::new(&mut lookup)).await.unwrap();
                    assert_eq!(req["method"], "_kite/standalone-params");
                    assert_eq!(req["params"]["threadId"], thread);
                    json_line(&mut lookup, &json!({"method":"turn/started"}))
                        .await
                        .unwrap();
                    json_line(&mut lookup, &json!({"id":req["id"],"result":params}))
                        .await
                        .unwrap();
                }
            };
            let mut buf = [0u8; 128];
            let n = conn.read(&mut buf).await.unwrap();
            assert_eq!(&buf[..n], b"{\"method\":\"ping\"}\n");
            conn.write_all(b"{\"result\":\"pong\"}\n").await.unwrap();
            let (r, mut w) = conn.into_split();
            let mut lines = BufReader::new(r).lines();
            query(Value::Null).await;
            let mut request: Value =
                serde_json::from_str(&lines.next_line().await.unwrap().unwrap()).unwrap();
            let params = request["params"]
                .as_object_mut()
                .unwrap()
                .remove("_kiteStandalone")
                .unwrap();
            assert_eq!(
                request,
                json!({"id":3, "method":"turn/start", "params":{"threadId":thread, "input":[]}})
            );
            w.write_all(b"{\"id\":3,\"result\":{\"turn\":{\"id\":\"t1\"}}}\n")
                .await
                .unwrap();
            query(params).await;
            assert_eq!(lines.next_line().await.unwrap().unwrap(), "finish");
            w.write_all(b"{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"id\":\"t1\"}}}\n")
                .await
                .unwrap();
            query(Value::Null).await;
            assert_eq!(lines.next_line().await.unwrap().unwrap(), "done");
        });

        let mut env = BTreeMap::new();
        env.insert("HOME".into(), root.path().to_string_lossy().into_owned());
        env.insert(
            "KITE_HARNESS_STATE_DIR".into(),
            harness_root.to_string_lossy().into_owned(),
        );
        // Point `bun` at a nonexistent path to prove native Rust proxy never spawns Bun.
        let cfg = Config {
            configuration_version: 1,
            node_id: "node-proxy-test".into(),
            machine: "proxy-host".into(),
            socket: state.join("host.sock"),
            backend: root.path().join("nonexistent-host.js"),
            terminal_path: PathBuf::from("none"),
            bun: root.path().join("nonexistent-bun"),
            systemctl: PathBuf::from("/bin/true"),
            launchctl: None,
            agent_memory_limit_bytes: crate::resources::default_agent_memory_limit(),
            source_path: None,
            push_service_account: None,
            services: vec![],
            sunshine: None,
            environment: env,
        };

        // session-create-open allowlist & lifecycle/notification wakes.
        let create_open_req = NodeRequest {
            method: "backend".into(),
            args: vec![
                "session-create-open".into(),
                "--terminal-path".into(),
                "none".into(),
            ],
            params: json!({}),
        };
        validate_args(&cfg, &create_open_req).unwrap();
        assert!(wakes_lifecycle(&create_open_req));
        assert!(wakes_notifications(&create_open_req));

        let sock_path = cfg.socket.clone();
        let server_task = tokio::spawn(serve(cfg));
        for _ in 0..100 {
            if sock_path.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }

        // Open bridge directly to `host.sock` for `backend proxy --pane kite-harness-<thread>`.
        let stream = UnixStream::connect(&sock_path).await.unwrap();
        let (read, mut write) = stream.into_split();
        json_line(
            &mut write,
            &NodeRequest {
                method: "backend".into(),
                args: vec![
                    "proxy".into(),
                    "--pane".into(),
                    format!("kite-harness-{thread}"),
                ],
                params: json!({}),
            },
        )
        .await
        .unwrap();
        let mut reader = BufReader::new(read);
        let ack = read_json(&mut reader).await.unwrap();
        assert_eq!(ack["ok"], true);

        wire::write(&mut write, wire::INPUT, b"{\"method\":\"ping\"}\n")
            .await
            .unwrap();
        let (kind, out) = wire::read(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, wire::OUTPUT);
        assert_eq!(out, b"{\"result\":\"pong\"}\n");
        let pane = format!("kite-harness-{thread}");
        let lookup = |pane: &str, thread: &str| NodeRequest {
            method: "standalone-params".into(),
            args: vec![pane.into(), thread.into()],
            params: Value::Null,
        };
        let get = || rpc(&sock_path, lookup(&pane, thread));
        assert!(get().await.unwrap().is_null());
        let args = json!({"provider":"codex","model":"chosen","policy":"strict"});
        let request = json!({"id":3,"method":"turn/start","params":{
            "threadId":thread, "input":[], "_kiteStandalone":args
        }});
        for part in format!("{request}\n").as_bytes().chunks(7) {
            wire::write(&mut write, wire::INPUT, part).await.unwrap();
        }
        let (kind, _) = wire::read(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, wire::OUTPUT);
        assert_eq!(get().await.unwrap(), args);
        assert!(
            rpc(&sock_path, lookup("other", thread))
                .await
                .unwrap()
                .is_null()
        );
        assert!(
            rpc(&sock_path, lookup(&pane, "other"))
                .await
                .unwrap()
                .is_null()
        );
        wire::write(&mut write, wire::INPUT, b"finish\n")
            .await
            .unwrap();
        let (kind, _) = wire::read(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, wire::OUTPUT);
        assert!(get().await.unwrap().is_null());
        wire::write(&mut write, wire::INPUT, b"done\n")
            .await
            .unwrap();
        let (kind, exit) = wire::read(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, wire::EXIT);
        assert_eq!(exit, 0i32.to_be_bytes());

        owner_task.await.unwrap();
        server_task.abort();
        let _ = server_task.await;
    }
}
