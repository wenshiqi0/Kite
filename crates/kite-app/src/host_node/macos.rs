//! Mac host installation and lifecycle. Swift consumes this structured CLI.
use super::*;
use std::{
    net::{SocketAddr, TcpStream},
    os::unix::fs::{MetadataExt, symlink},
};

const NODE: &str = "io.github.wenshiqi0.kite.node";
const MAX_PLIST_BYTES: u64 = 64 * 1024;
const MAX_PLIST_XML_NODES: u32 = 4096;

fn private(path: &Path) -> Result<()> {
    fs::create_dir_all(path)?;
    let info = fs::symlink_metadata(path)?;
    if !info.is_dir() || info.uid() != fs::metadata(default_path(".")?)?.uid() {
        return Err(Error::Config(
            "host directory must be user-owned and not a symlink",
        ));
    }
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    Ok(())
}
fn atomic(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    let pending = path.with_extension(format!("{}.pending", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(&pending)?;
    use std::io::Write;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    fs::rename(pending, path)?;
    Ok(())
}
fn executable(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|s| s.is_file() && s.permissions().mode() & 0o111 != 0)
}
fn search_path() -> Result<String> {
    let home = default_path("")?;
    let mut paths = vec![
        home.join(".local/lib/kite/macos/codex/node_modules/.bin"),
        home.join(".local/bin"),
        home.join(".cargo/bin"),
        home.join(".bun/bin"),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
    ];
    if let Ok(entries) = fs::read_dir(home.join(".nvm/versions/node")) {
        let mut bins: Vec<_> = entries.flatten().map(|e| e.path().join("bin")).collect();
        bins.sort();
        bins.reverse();
        paths.extend(bins);
    }
    paths.extend(std::env::split_paths(
        &std::env::var_os("PATH").unwrap_or_default(),
    ));
    paths.extend([
        PathBuf::from("/usr/bin"),
        "/bin".into(),
        "/usr/sbin".into(),
        "/sbin".into(),
    ]);
    Ok(std::env::join_paths(paths)
        .map_err(|_| Error::Config("invalid executable search path"))?
        .to_string_lossy()
        .into_owned())
}
fn find(name: &str) -> Option<PathBuf> {
    if name == "bun" {
        let sibling = std::env::current_exe().ok()?.with_file_name("bun");
        if executable(&sibling) {
            return Some(sibling);
        }
    }
    std::env::split_paths(&search_path().ok()?)
        .map(|p| p.join(name))
        .find(|p| executable(p))
}
fn sunshine() -> Option<PathBuf> {
    [
        default_path("Applications/Sunshine.app").ok()?,
        "/Applications/Sunshine.app".into(),
    ]
    .into_iter()
    .find(|p| p.join("Contents/Info.plist").is_file())
}
async fn command(path: &Path, args: &[&str]) -> Result<Vec<u8>> {
    let mut c = Command::new(path);
    c.args(args).env("PATH", search_path()?);
    bounded_output_with_timeout(c, Duration::from_secs(8)).await
}
async fn terminal_running(path: &Path) -> bool {
    is_herdr_core_name(path)
        && command(path, &["server", "status", "--json"])
            .await
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .is_some_and(|v| v["pid"].is_u64())
}
pub(super) async fn sunshine_ready() -> bool {
    let bytes = command(
        Path::new("/usr/bin/curl"),
        &[
            "--silent",
            "--fail",
            "--noproxy",
            "*",
            "--max-time",
            "2",
            "http://127.0.0.1:47989/serverinfo",
        ],
    )
    .await;
    bytes.is_ok_and(|b| b.len() < 65536 && String::from_utf8_lossy(&b).contains("<uniqueid>"))
}
async fn inspect() -> Result<Value> {
    let socket = default_path(".local/state/kite/node/host.sock")?;
    let node = rpc(&socket, NodeRequest::new("status")).await.ok();
    let terminal_path = node
        .as_ref()
        .and_then(|n| n["configuration"]["terminal"]["executable"].as_str())
        .map(PathBuf::from)
        .filter(|p| is_herdr_core_name(p))
        .or_else(|| find("herdr-core"))
        .or_else(|| find("hc"));
    let bun = find("bun");
    let hostname = command(Path::new("/usr/sbin/scutil"), &["--get", "LocalHostName"])
        .await
        .ok()
        .and_then(|b| String::from_utf8(b).ok())
        .map(|s| format!("{}.local", s.trim()))
        .unwrap_or_default();
    let username = command(Path::new("/usr/bin/id"), &["-un"])
        .await
        .ok()
        .and_then(|b| String::from_utf8(b).ok())
        .unwrap_or_default();
    let ssh = TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], 22)),
        Duration::from_millis(300),
    )
    .is_ok();
    let terminal_active = match &terminal_path {
        Some(path) => terminal_running(path).await,
        None => false,
    };
    let desktop = sunshine_ready().await;
    Ok(
        json!({"configured":default_path(".config/kite/node.json")?.is_file(),"hostname":hostname,"username":username.trim(),"sshPort":22,"sshAvailable":ssh,"dependencies":{"terminal":terminal_path,"bun":bun,"sunshine":sunshine()},"hostApplication":default_path(".local/lib/kite/macos/Kite Host.app")?,"terminalRunning":terminal_active,"desktopAvailable":desktop,"chatAvailable":node.is_some() && terminal_active,"node":node,"resourceLimitsAvailable":false}),
    )
}
fn is_xml_char(c: char) -> bool {
    matches!(
        c as u32,
        0x9 | 0xA | 0xD | 0x20..=0xD7FF | 0xE000..=0xFFFD | 0x10000..=0x10FFFF
    )
}
fn is_valid_env_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 256
        && !key.contains('=')
        && !key
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || !is_xml_char(c))
}
fn is_valid_env_value(value: &str) -> bool {
    value.chars().all(is_xml_char)
}
fn xml(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for c in value.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\r' => out.push_str("&#13;"),
            _ => out.push(c),
        }
    }
    out
}
fn plist_text(node: roxmltree::Node<'_, '_>) -> Option<String> {
    let mut out = String::new();
    for child in node.children() {
        if child.is_text() {
            if let Some(text) = child.text() {
                out.push_str(text);
            }
        } else if child.is_element() {
            return None;
        }
    }
    Some(out)
}
fn parse_plist_environment(xml: &str) -> Result<BTreeMap<String, String>> {
    if xml.len() as u64 > MAX_PLIST_BYTES {
        return Err(Error::Config(
            "existing launch agent plist exceeds size limit; review before updating",
        ));
    }
    let doc = roxmltree::Document::parse_with_options(
        xml,
        roxmltree::ParsingOptions {
            allow_dtd: true,
            nodes_limit: MAX_PLIST_XML_NODES,
            ..Default::default()
        },
    )
    .map_err(|error| match error {
        roxmltree::Error::NodesLimitReached => Error::Config(
            "existing launch agent plist exceeds XML node limit; review before updating",
        ),
        _ => Error::Config(
            "existing launch agent plist is invalid XML; review or remove before updating",
        ),
    })?;
    let root = doc.root_element();
    if !root.has_tag_name("plist") {
        return Err(Error::Config(
            "existing launch agent plist is invalid XML; review or remove before updating",
        ));
    }
    let mut top_elements = root.children().filter(|n| n.is_element());
    let top_dict = match (top_elements.next(), top_elements.next()) {
        (Some(node), None) if node.has_tag_name("dict") => node,
        _ => {
            return Err(Error::Config(
                "existing launch agent plist is invalid XML; review or remove before updating",
            ));
        }
    };
    let mut top_children = top_dict.children().filter(|n| n.is_element());
    let mut env_node = None;
    while let Some(key_node) = top_children.next() {
        let val_node = top_children.next().ok_or(Error::Config(
            "existing launch agent plist is invalid XML; review or remove before updating",
        ))?;
        if !key_node.has_tag_name("key") {
            return Err(Error::Config(
                "existing launch agent plist is invalid XML; review or remove before updating",
            ));
        }
        let key = plist_text(key_node).ok_or(Error::Config(
            "existing launch agent plist is invalid XML; review or remove before updating",
        ))?;
        if key == "EnvironmentVariables" {
            env_node = Some(val_node);
        }
    }
    let Some(env_dict) = env_node else {
        return Ok(BTreeMap::new());
    };
    if !env_dict.has_tag_name("dict") {
        return Err(Error::Config(
            "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
        ));
    }
    let mut env = BTreeMap::new();
    let mut env_children = env_dict.children().filter(|n| n.is_element());
    while let Some(key_node) = env_children.next() {
        let val_node = env_children.next().ok_or(Error::Config(
            "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
        ))?;
        if !key_node.has_tag_name("key") || !val_node.has_tag_name("string") {
            return Err(Error::Config(
                "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
            ));
        }
        let key = plist_text(key_node).ok_or(Error::Config(
            "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
        ))?;
        let value = plist_text(val_node).ok_or(Error::Config(
            "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
        ))?;
        if !is_valid_env_key(&key) || !is_valid_env_value(&value) {
            return Err(Error::Config(
                "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
            ));
        }
        env.insert(key, value);
    }
    Ok(env)
}
fn read_existing_plist_env(path: &Path, owner_uid: u32) -> Result<BTreeMap<String, String>> {
    let lstat = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
        Err(error) => return Err(error.into()),
    };
    if lstat.file_type().is_symlink() || !lstat.file_type().is_file() {
        return Err(Error::Config(
            "existing launch agent plist must be a user-owned regular file",
        ));
    }
    if lstat.uid() != owner_uid {
        return Err(Error::Config(
            "existing launch agent plist must be user-owned",
        ));
    }
    if lstat.permissions().mode() & 0o022 != 0 {
        return Err(Error::Config(
            "existing launch agent plist must not be writable by group or others",
        ));
    }
    if lstat.len() > MAX_PLIST_BYTES {
        return Err(Error::Config(
            "existing launch agent plist exceeds size limit; review before updating",
        ));
    }
    let file = fs::File::open(path)?;
    let fstat = file.metadata()?;
    if !fstat.file_type().is_file()
        || fstat.uid() != owner_uid
        || fstat.permissions().mode() & 0o022 != 0
        || fstat.dev() != lstat.dev()
        || fstat.ino() != lstat.ino()
    {
        return Err(Error::Config(
            "existing launch agent plist changed during verification",
        ));
    }
    use std::io::Read;
    let mut bytes = Vec::new();
    file.take(MAX_PLIST_BYTES + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_PLIST_BYTES {
        return Err(Error::Config(
            "existing launch agent plist exceeds size limit; review before updating",
        ));
    }
    if bytes.starts_with(b"bplist") {
        return Err(Error::Config(
            "existing launch agent plist is binary; convert to XML before updating",
        ));
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| {
        Error::Config(
            "existing launch agent plist is not valid UTF-8 XML; review or remove before updating",
        )
    })?;
    parse_plist_environment(text)
}
fn merge_config_environment(
    existing: Option<&BTreeMap<String, String>>,
    refreshed_path: &str,
) -> BTreeMap<String, String> {
    let mut environment = existing.cloned().unwrap_or_default();
    environment.insert("PATH".into(), refreshed_path.to_owned());
    environment
}
fn merge_plist_environment(
    existing: BTreeMap<String, String>,
    refreshed_path: &str,
) -> Result<BTreeMap<String, String>> {
    if !is_valid_env_value(refreshed_path) {
        return Err(Error::Config("invalid executable search path"));
    }
    let mut environment = BTreeMap::new();
    for (key, value) in existing {
        if key == "PATH" {
            continue;
        }
        if !is_valid_env_key(&key) || !is_valid_env_value(&value) {
            return Err(Error::Config(
                "existing launch agent plist has invalid EnvironmentVariables; review or remove before updating",
            ));
        }
        environment.insert(key, value);
    }
    environment.insert("PATH".into(), refreshed_path.to_owned());
    Ok(environment)
}
fn plist(
    label: &str,
    argv: &[String],
    environment: &BTreeMap<String, String>,
    log: &Path,
    keep_alive: bool,
) -> String {
    let argv = argv
        .iter()
        .map(|a| format!("<string>{}</string>", xml(a)))
        .collect::<String>();
    let env = environment
        .iter()
        .map(|(k, v)| format!("<key>{}</key><string>{}</string>", xml(k), xml(v)))
        .collect::<String>();
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>Label</key><string>{}</string><key>ProgramArguments</key><array>{argv}</array><key>EnvironmentVariables</key><dict>{env}</dict><key>RunAtLoad</key><true/><key>KeepAlive</key>{}<key>AbandonProcessGroup</key><true/><key>ThrottleInterval</key><integer>10</integer><key>Umask</key><integer>63</integer><key>StandardOutPath</key><string>{}</string><key>StandardErrorPath</key><string>{}</string></dict></plist>",
        xml(label),
        if keep_alive {
            "<true/>"
        } else {
            "<dict><key>SuccessfulExit</key><false/></dict>"
        },
        xml(&log.to_string_lossy()),
        xml(&log.to_string_lossy())
    )
}
fn render_verified_plist(
    label: &str,
    argv: &[String],
    environment: &BTreeMap<String, String>,
    log: &Path,
    keep_alive: bool,
) -> Result<String> {
    if !is_valid_env_value(label)
        || !is_valid_env_value(&log.to_string_lossy())
        || argv.iter().any(|arg| !is_valid_env_value(arg))
        || environment
            .iter()
            .any(|(k, v)| !is_valid_env_key(k) || !is_valid_env_value(v))
    {
        return Err(Error::Config(
            "launch agent plist contains invalid XML characters",
        ));
    }
    let rendered = plist(label, argv, environment, log, keep_alive);
    if rendered.len() as u64 > MAX_PLIST_BYTES {
        return Err(Error::Config(
            "launch agent plist exceeds maximum supported size",
        ));
    }
    let reparsed = parse_plist_environment(&rendered)
        .map_err(|_| Error::Config("rendered launch agent plist failed verification"))?;
    if reparsed != *environment {
        return Err(Error::Config(
            "rendered launch agent plist environment mismatch",
        ));
    }
    Ok(rendered)
}
fn prepare_updated_plist(
    plist_path: &Path,
    owner_uid: u32,
    label: &str,
    argv: &[String],
    refreshed_path: &str,
    log: &Path,
    keep_alive: bool,
) -> Result<String> {
    let existing_plist_env = read_existing_plist_env(plist_path, owner_uid)?;
    let plist_environment = merge_plist_environment(existing_plist_env, refreshed_path)?;
    render_verified_plist(label, argv, &plist_environment, log, keep_alive)
}
async fn install(args: &[String], restart: bool) -> Result<Value> {
    if !args.len().is_multiple_of(2) {
        return Err(Error::Config("host install accepts --terminal-path PATH"));
    }
    let mut terminal_path = fs::read(default_path(".config/kite/node.json")?)
        .ok()
        .and_then(|v| serde_json::from_slice::<Config>(&v).ok())
        .map(|c| c.terminal_path)
        .filter(|p| p.is_file())
        .filter(|p| is_herdr_core_name(p))
        .or_else(|| find("herdr-core"))
        .or_else(|| find("hc"));
    let bun = find("bun");
    for pair in args.as_chunks::<2>().0 {
        match pair[0].as_str() {
            "--terminal-path" => terminal_path = Some(pair[1].clone().into()),
            _ => {
                return Err(Error::Config(
                    "host install accepts only --terminal-path PATH",
                ));
            }
        }
    }
    let terminal_path = fs::canonicalize(terminal_path.ok_or(Error::Config(
        "install Herdr Core from https://herdr.dev/core/ first",
    ))?)?;
    let bun = fs::canonicalize(bun.ok_or(Error::Config("bundled Bun runtime is missing"))?)?;
    if !executable(&terminal_path)
        || !executable(&bun)
        || !is_herdr_core_name(&terminal_path)
        || !is_verified_herdr_core(&terminal_path)
    {
        return Err(Error::Config("Herdr Core or Bun is unavailable"));
    }
    command(&bun, &["--version"]).await?;
    let root = default_path(".local/lib/kite/macos")?;
    private(&root)?;
    let binary = std::env::current_exe()?;
    let platform = binary.with_file_name("host-platform");
    if !executable(&platform) {
        return Err(Error::Config("bundled Mac platform component is missing"));
    }
    let digest = kite_agent::fingerprint(&format!(
        "{}:{}:{}",
        hex_digest(&binary).await?,
        hex_digest(&bun).await?,
        hex_digest(&platform).await?
    ));
    let generation = root.join(digest);
    private(&generation)?;
    let source_app = binary
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .ok_or(Error::Config("missing host application bundle"))?;
    if source_app.file_name().is_none_or(|n| n != "Kite Host.app")
        || !source_app.join("Contents/Info.plist").is_file()
    {
        return Err(Error::Config("use the bundled Kite Host application"));
    }
    command(
        Path::new("/usr/bin/codesign"),
        &[
            "--verify",
            "--deep",
            "--strict",
            source_app
                .to_str()
                .ok_or(Error::Config("invalid host app path"))?,
        ],
    )
    .await?;
    let staged_app = generation.join("Kite Host.app");
    if !staged_app.exists() {
        command(
            Path::new("/usr/bin/ditto"),
            &[
                source_app
                    .to_str()
                    .ok_or(Error::Config("invalid source path"))?,
                staged_app
                    .to_str()
                    .ok_or(Error::Config("invalid staged path"))?,
            ],
        )
        .await?;
    }
    // Both bundle ID/signing requirement AND the on-disk path remain stable for
    // TCC. Never ask users to authorize a different hash-directory executable.
    let installed_app = root.join("Kite Host.app");
    let next_app = root.join(format!(".Kite-Host-next-{}.app", std::process::id()));
    command(
        Path::new("/usr/bin/ditto"),
        &[
            staged_app
                .to_str()
                .ok_or(Error::Config("invalid staged path"))?,
            next_app
                .to_str()
                .ok_or(Error::Config("invalid next path"))?,
        ],
    )
    .await?;
    command(
        Path::new("/usr/bin/codesign"),
        &[
            "--verify",
            "--deep",
            "--strict",
            next_app
                .to_str()
                .ok_or(Error::Config("invalid next path"))?,
        ],
    )
    .await?;
    let socket = default_path(".local/state/kite/node/host.sock")?;
    private(
        socket
            .parent()
            .ok_or(Error::Config("missing node directory"))?,
    )?;
    let config_path = default_path(".config/kite/node.json")?;
    private(
        config_path
            .parent()
            .ok_or(Error::Config("missing config directory"))?,
    )?;
    let existing = if config_path.exists() {
        let c: Config = serde_json::from_slice(&fs::read(&config_path)?)?;
        if c.launchctl.as_deref() != Some(Path::new("/bin/launchctl")) {
            return Err(Error::Config(
                "existing non-Mac node configuration must be reviewed before migration",
            ));
        }
        Some(c)
    } else {
        None
    };
    let agents = default_path("Library/LaunchAgents")?;
    let plist_path = agents.join(format!("{NODE}.plist"));
    let owner_uid = fs::metadata(default_path(".")?)?.uid();
    let installed_bin = installed_app.join("Contents/MacOS");
    let logs = root.join("logs");
    let log = logs.join(format!("{NODE}.log"));
    let argv = vec![
        installed_bin
            .join("kite-node")
            .to_string_lossy()
            .into_owned(),
        "serve".into(),
        "--config".into(),
        config_path.to_string_lossy().into_owned(),
    ];
    let refreshed_path = search_path()?;
    // Validate the existing plist and verify the rendered replacement can be
    // parsed back within the same size/node limits before bootout or bundle swap.
    let rendered_plist = match prepare_updated_plist(
        &plist_path,
        owner_uid,
        NODE,
        &argv,
        &refreshed_path,
        &log,
        true,
    ) {
        Ok(rendered) => rendered,
        Err(error) => {
            let _ = fs::remove_dir_all(&next_app);
            return Err(error);
        }
    };
    if loaded(NODE).await {
        if !restart {
            fs::remove_dir_all(&next_app)?;
            return Err(Error::Config("use host update while the node is running"));
        }
        command(
            Path::new("/bin/launchctl"),
            &["bootout", &format!("{}/{NODE}", domain()?)],
        )
        .await?;
    }
    if installed_app.exists() {
        let previous = root.join(format!(".Kite-Host-previous-{}", std::process::id()));
        fs::rename(&installed_app, &previous)?;
        if let Err(error) = fs::rename(&next_app, &installed_app) {
            let _ = fs::rename(&previous, &installed_app);
            return Err(error.into());
        }
        // The update controller may itself be executing the previous copy.
        // Retain that private backup until a later maintenance pass.
    } else {
        fs::rename(&next_app, &installed_app)?;
    }
    command(Path::new("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"), &["-f",installed_app.to_str().ok_or(Error::Config("invalid installed app path"))?]).await?;
    // Keep node.json environment (including provider keys) in node.json rather
    // than mirroring it into the launchd plist, so Config::current() reloads and
    // removals stay authoritative without duplicating secrets into LaunchAgents.
    let environment =
        merge_config_environment(existing.as_ref().map(|c| &c.environment), &refreshed_path);
    let machine = inspect().await?["hostname"]
        .as_str()
        .unwrap_or("Mac")
        .to_owned();
    let config = Config {
        configuration_version: existing
            .as_ref()
            .map_or(0, |config| config.configuration_version),
        sunshine: existing.as_ref().and_then(|config| config.sunshine.clone()),
        node_id: existing
            .as_ref()
            .map(|c| c.node_id.clone())
            .unwrap_or_else(|| {
                format!(
                    "mac-{}",
                    &kite_agent::fingerprint(&format!(
                        "{}:{:?}",
                        machine,
                        std::time::SystemTime::now()
                    ))[..20]
                )
            }),
        machine,
        socket,
        backend: generation.join("host.js"),
        terminal_path,
        bun: installed_bin.join("bun"),
        systemctl: "/usr/bin/false".into(),
        launchctl: Some("/bin/launchctl".into()),
        agent_memory_limit_bytes: crate::resources::default_agent_memory_limit(),
        source_path: None,
        push_service_account: existing.and_then(|c| c.push_service_account),
        services: vec![],
        environment,
    };
    config.validate()?;
    atomic(&config_path, &serde_json::to_vec_pretty(&config)?, 0o600)?;
    fs::create_dir_all(&agents)?;
    private(&logs)?;
    let bin = default_path(".local/bin")?;
    install_cli_symlinks(&bin, &installed_bin)?;
    {
        if !log.exists() {
            fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(&log)?;
        }
        atomic(&plist_path, rendered_plist.as_bytes(), 0o600)?;
    }
    Ok(json!({"installed":true,"nodeId":config.node_id,"restartRequired":loaded(NODE).await}))
}
fn install_cli_symlinks(bin: &Path, installed_bin: &Path) -> Result<()> {
    fs::create_dir_all(bin)?;
    let link = bin.join("kite-node");
    if link.exists() && !fs::symlink_metadata(&link)?.file_type().is_symlink() {
        return Err(Error::Config(
            "existing kite-node executable must be reviewed before replacement",
        ));
    }
    let pending = bin.join("kite-node.pending");
    let _ = fs::remove_file(&pending);
    symlink(installed_bin.join("kite-node"), &pending)?;
    fs::rename(pending, link)?;
    let cli_link = bin.join("kite");
    let cli_ok = match fs::symlink_metadata(&cli_link) {
        Ok(meta) => meta.file_type().is_symlink(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => true,
        Err(err) => return Err(err.into()),
    };
    if cli_ok {
        let cli_pending = bin.join("kite.pending");
        let _ = fs::remove_file(&cli_pending);
        symlink("kite-node", &cli_pending)?;
        fs::rename(cli_pending, cli_link)?;
    }
    Ok(())
}
async fn hex_digest(path: &Path) -> Result<String> {
    let bytes = command(
        Path::new("/usr/bin/shasum"),
        &[
            "-a",
            "256",
            path.to_str()
                .ok_or(Error::Config("non-UTF8 executable path"))?,
        ],
    )
    .await?;
    Ok(String::from_utf8_lossy(&bytes)
        .split_whitespace()
        .next()
        .ok_or(Error::Protocol("missing binary digest"))?
        .into())
}
fn domain() -> Result<String> {
    Ok(format!("gui/{}", fs::metadata(default_path(".")?)?.uid()))
}
async fn loaded(label: &str) -> bool {
    let Ok(domain) = domain() else { return false };
    command(
        Path::new("/bin/launchctl"),
        &["print", &format!("{domain}/{label}")],
    )
    .await
    .is_ok()
}
async fn enable() -> Result<Value> {
    let config: Config =
        serde_json::from_slice(&fs::read(default_path(".config/kite/node.json")?)?)?;
    config.validate()?;
    if config.launchctl.as_deref() != Some(Path::new("/bin/launchctl")) {
        return Err(Error::Config("host is not configured for launchd"));
    }
    {
        let label = NODE;
        command(
            Path::new("/bin/launchctl"),
            &["enable", &format!("{}/{label}", domain()?)],
        )
        .await?;
        if loaded(label).await {
            launchd::start(Path::new("/bin/launchctl"), label).await?;
        } else {
            command(
                Path::new("/bin/launchctl"),
                &[
                    "bootstrap",
                    &domain()?,
                    default_path(&format!("Library/LaunchAgents/{label}.plist"))?
                        .to_str()
                        .ok_or(Error::Config("invalid launch agent path"))?,
                ],
            )
            .await?;
        }
    }
    for _ in 0..30 {
        let status = inspect().await?;
        if status["chatAvailable"] == true {
            return Ok(status);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Err(Error::Unavailable(
        "host did not become ready; inspect private node/Herdr logs".into(),
    ))
}
const MAC_SUNSHINE_DEFAULT_CONF: &[u8] =
    b"# Kite Mac host: first setup stays on this computer.\norigin_web_ui_allowed = pc\nupnp = disabled\n";

fn entry_absent(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(false),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(true),
        Err(err) => Err(err.into()),
    }
}

fn create_if_absent(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    if !entry_absent(path)? {
        return Ok(());
    }
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let pending = path.with_extension(format!("{}.{stamp}.pending", std::process::id()));
    let mut file = fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(&pending)?;
    let result = (|| -> std::io::Result<()> {
        use std::io::Write;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        fs::set_permissions(&pending, fs::Permissions::from_mode(mode))?;
        match fs::hard_link(&pending, path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
            Err(err) => Err(err),
        }
    })();
    let _ = fs::remove_file(&pending);
    result?;
    Ok(())
}

fn seed_mac_sunshine_config(sunshine_dir: &Path) -> Result<PathBuf> {
    let config = sunshine_dir.join("sunshine.conf");
    let apps = sunshine_dir.join("apps.json");
    if entry_absent(&config)? || entry_absent(&apps)? {
        private(sunshine_dir)?;
    }
    create_if_absent(&config, MAC_SUNSHINE_DEFAULT_CONF, 0o600)?;
    if entry_absent(&apps)? {
        let default_apps = json!({
            "env": {},
            "apps": [
                {
                    "name": "Desktop",
                    "image-path": "desktop.png",
                    "prep-cmd": [
                        {
                            "do": "/usr/bin/caffeinate -u -t 2",
                            "undo": ""
                        }
                    ]
                }
            ]
        });
        let body = format!("{}\n", serde_json::to_string_pretty(&default_apps)?);
        create_if_absent(&apps, body.as_bytes(), 0o600)?;
    }
    Ok(config)
}

pub(super) fn run(args: &[String]) -> Result<i32> {
    // All app windows and CLI clients share one bounded installation/lifecycle lease.
    let _lease = if args.first().is_some_and(|s| s != "inspect") {
        let root = default_path(".local/lib/kite/macos")?;
        private(&root)?;
        let lock = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .mode(0o600)
            .open(root.join("setup.lock"))?;
        lock.try_lock()
            .map_err(|_| Error::Config("another Mac host setup is in progress"))?;
        Some(NodeLock(lock))
    } else {
        None
    };
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()?;
    runtime.block_on(async {
        let result = match args.first().map(String::as_str) {
            Some("inspect") if args.len() == 1 => inspect().await?,
            Some("install") => install(&args[1..],false).await?,
            Some("enable") if args.len() == 1 => enable().await?,
            Some("update") if args.len() == 1 => {
                install(&[],true).await?;
                enable().await?
            }
            Some("disable") if args.len() == 1 => {
                command(
                    Path::new("/bin/launchctl"),
                    &["disable", &format!("{}/{NODE}", domain()?)],
                )
                .await?;
                if loaded(NODE).await {
                    command(
                        Path::new("/bin/launchctl"),
                        &["bootout", &format!("{}/{NODE}", domain()?)],
                    )
                    .await?;
                }
                json!({"disabled":true,"agentsPreserved":true})
            }
            Some("sunshine") if args.len() == 1 => {
                let app = sunshine()
                    .ok_or(Error::Config("install the official Sunshine Mac app first"))?;
                let config = seed_mac_sunshine_config(&default_path(".config/sunshine")?)?;
                command(
                    Path::new("/usr/bin/open"),
                    &[
                        app.to_str().ok_or(Error::Config("invalid Sunshine path"))?,
                        "--args",
                        config
                            .to_str()
                            .ok_or(Error::Config("invalid Sunshine config path"))?,
                    ],
                )
                .await?;
                json!({"requested":true})
            }
            _ => {
                return Err(Error::Config(
                    "host expects inspect, install [--terminal-path PATH], enable, disable or sunshine",
                ));
            }
        };
        println!("{result}");
        Ok(0)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn current_uid(dir: &Path) -> u32 {
        fs::metadata(dir).unwrap().uid()
    }

    fn sample_argv() -> Vec<String> {
        vec!["/Users/test/kite-node".into(), "serve".into()]
    }

    #[test]
    fn seed_mac_sunshine_config_seeds_wake_prep_cmd_and_preserves_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let sunshine_dir = dir.path().join("sunshine");

        let config = seed_mac_sunshine_config(&sunshine_dir).unwrap();
        assert_eq!(config, sunshine_dir.join("sunshine.conf"));
        assert_eq!(fs::read(&config).unwrap(), MAC_SUNSHINE_DEFAULT_CONF);
        assert_eq!(fs::metadata(&config).unwrap().mode() & 0o777, 0o600);

        let apps_path = sunshine_dir.join("apps.json");
        assert_eq!(fs::metadata(&apps_path).unwrap().mode() & 0o777, 0o600);
        let apps: Value = serde_json::from_slice(&fs::read(&apps_path).unwrap()).unwrap();
        assert_eq!(apps["apps"][0]["name"], "Desktop");
        assert_eq!(
            apps["apps"][0]["prep-cmd"][0]["do"],
            "/usr/bin/caffeinate -u -t 2"
        );
        assert_eq!(apps["apps"][0]["prep-cmd"][0]["undo"], "");

        let custom_conf = b"origin_web_ui_allowed = lan\n";
        let custom_apps = b"{\"env\":{},\"apps\":[{\"name\":\"Custom\"}]}\n";
        fs::write(&config, custom_conf).unwrap();
        fs::write(&apps_path, custom_apps).unwrap();

        seed_mac_sunshine_config(&sunshine_dir).unwrap();
        assert_eq!(fs::read(&config).unwrap(), custom_conf);
        assert_eq!(fs::read(&apps_path).unwrap(), custom_apps);
    }

    #[test]
    fn seed_mac_sunshine_config_preserves_dangling_symlinks_without_overwriting() {
        let dir = tempfile::tempdir().unwrap();
        let sunshine_dir = dir.path().join("sunshine");
        fs::create_dir_all(&sunshine_dir).unwrap();

        let conf_path = sunshine_dir.join("sunshine.conf");
        let apps_path = sunshine_dir.join("apps.json");
        symlink("missing-volume/sunshine.conf", &conf_path).unwrap();
        symlink("missing-volume/apps.json", &apps_path).unwrap();

        seed_mac_sunshine_config(&sunshine_dir).unwrap();
        assert!(
            fs::symlink_metadata(&conf_path)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(
            fs::read_link(&conf_path).unwrap(),
            Path::new("missing-volume/sunshine.conf")
        );
        assert!(
            fs::symlink_metadata(&apps_path)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(
            fs::read_link(&apps_path).unwrap(),
            Path::new("missing-volume/apps.json")
        );
    }

    #[test]
    fn launch_agent_preserves_argv_and_uses_private_logs() {
        let env = merge_plist_environment(BTreeMap::new(), "/path&bin").unwrap();
        let p = render_verified_plist(
            NODE,
            &["/Users/test/with space/kite-node".into(), "serve".into()],
            &env,
            Path::new("/private/log"),
            true,
        )
        .unwrap();
        assert!(p.contains("<string>/Users/test/with space/kite-node</string>"));
        assert!(p.contains("<key>PATH</key><string>/path&amp;bin</string>"));
        assert!(p.contains("<key>Umask</key><integer>63</integer>"));
        assert!(p.contains("AbandonProcessGroup"));
    }

    #[test]
    fn update_preserves_existing_plist_and_config_custom_env_while_refreshing_path() {
        let dir = tempfile::tempdir().unwrap();
        let uid = current_uid(dir.path());
        let plist_path = dir.path().join(format!("{NODE}.plist"));
        let existing_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.github.wenshiqi0.kite.node</string>
    <key>KeepAlive</key>
    <dict>
        <key>EnvironmentVariables</key>
        <dict>
            <key>NESTED_IGNORED</key>
            <string>should-not-win</string>
        </dict>
    </dict>
    <!-- operator overrides -->
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/stale/old/bin</string>
        <key>KITE_TAILSCALE_SOCKET</key>
        <string>/var/run/tailscaled.socket</string>
        <key>EMPTY_OVERRIDE</key>
        <string/>
        <key>CUSTOM_PROXY</key>
        <string>http://127.0.0.1:7890</string>
    </dict>
</dict>
</plist>"#;
        atomic(&plist_path, existing_xml.as_bytes(), 0o600).unwrap();

        let existing_config_env = BTreeMap::from([
            ("PATH".to_owned(), "/stale/config/bin".to_owned()),
            ("KITE_ENABLE_ANTIGRAVITY".to_owned(), "1".to_owned()),
            ("GEMINI_API_KEY".to_owned(), "secret-token".to_owned()),
        ]);
        let refreshed_path = "/opt/homebrew/bin:/usr/bin:/bin";
        let next_config_env = merge_config_environment(Some(&existing_config_env), refreshed_path);
        assert_eq!(next_config_env["KITE_ENABLE_ANTIGRAVITY"], "1");
        assert_eq!(next_config_env["GEMINI_API_KEY"], "secret-token");
        assert_eq!(next_config_env["PATH"], refreshed_path);

        let rendered = prepare_updated_plist(
            &plist_path,
            uid,
            NODE,
            &sample_argv(),
            refreshed_path,
            Path::new("/private/log"),
            true,
        )
        .unwrap();
        assert!(!rendered.contains("/stale/old/bin"));
        assert!(!rendered.contains("NESTED_IGNORED"));
        assert!(!rendered.contains("GEMINI_API_KEY"));
        assert!(!rendered.contains("secret-token"));
        assert!(!rendered.contains("KITE_ENABLE_ANTIGRAVITY"));

        let parsed = parse_plist_environment(&rendered).unwrap();
        assert_eq!(
            parsed,
            BTreeMap::from([
                (
                    "CUSTOM_PROXY".to_owned(),
                    "http://127.0.0.1:7890".to_owned()
                ),
                ("EMPTY_OVERRIDE".to_owned(), String::new()),
                (
                    "KITE_TAILSCALE_SOCKET".to_owned(),
                    "/var/run/tailscaled.socket".to_owned(),
                ),
                ("PATH".to_owned(), refreshed_path.to_owned()),
            ])
        );
    }

    #[test]
    fn plist_xml_escaping_round_trips_without_double_escaping_or_quote_bloat() {
        let dir = tempfile::tempdir().unwrap();
        let uid = current_uid(dir.path());
        let plist_path = dir.path().join(format!("{NODE}.plist"));

        let quotes_payload = "a\"".repeat(10_000);
        let initial = BTreeMap::from([
            (
                "CUSTOM&KEY<1>".to_owned(),
                "a&b<c>\"d\"'e'=1\r\nline2".to_owned(),
            ),
            ("EXTRA".to_owned(), quotes_payload.clone()),
            (
                "KITE_TAILSCALE_SOCKET".to_owned(),
                "/var/run/tailscaled&test.socket".to_owned(),
            ),
        ]);
        let refreshed_path = "/opt/a&b/<bin>:\"/usr/bin\"";
        let env1 = merge_plist_environment(initial, refreshed_path).unwrap();
        let rendered1 = render_verified_plist(
            NODE,
            &sample_argv(),
            &env1,
            Path::new("/private/log&out"),
            true,
        )
        .unwrap();
        assert!(rendered1.contains("<key>CUSTOM&amp;KEY&lt;1&gt;</key>"));
        assert!(rendered1.contains("<string>a&amp;b&lt;c&gt;\"d\"'e'=1&#13;\nline2</string>"));
        assert!(
            rendered1
                .contains("<key>PATH</key><string>/opt/a&amp;b/&lt;bin&gt;:\"/usr/bin\"</string>")
        );
        assert!(rendered1.len() < 30_000);

        atomic(&plist_path, rendered1.as_bytes(), 0o600).unwrap();

        // Consecutive updates preserve all entries identically without expansion or loss.
        let rendered2 = prepare_updated_plist(
            &plist_path,
            uid,
            NODE,
            &sample_argv(),
            refreshed_path,
            Path::new("/private/log&out"),
            true,
        )
        .unwrap();
        assert_eq!(rendered2, rendered1);
        let parsed2 = parse_plist_environment(&rendered2).unwrap();
        assert_eq!(parsed2, env1);
        assert_eq!(parsed2["EXTRA"], quotes_payload);
    }

    #[test]
    fn consecutive_updates_refuse_crossing_size_or_node_limits_without_overwriting() {
        let dir = tempfile::tempdir().unwrap();
        let uid = current_uid(dir.path());
        let plist_path = dir.path().join(format!("{NODE}.plist"));

        // Existing valid XML plist near MAX_PLIST_BYTES where a longer refreshed PATH
        // pushes the rendered output past MAX_PLIST_BYTES: fail closed and keep original.
        let near_limit_value = "v".repeat((MAX_PLIST_BYTES as usize) - 1024);
        let initial_xml = plist(
            NODE,
            &sample_argv(),
            &BTreeMap::from([
                ("LARGE_VALUE".to_owned(), near_limit_value),
                (
                    "KITE_TAILSCALE_SOCKET".to_owned(),
                    "/var/run/tailscaled.socket".to_owned(),
                ),
                ("PATH".to_owned(), "/bin".to_owned()),
            ]),
            Path::new("/private/log"),
            true,
        );
        assert!(initial_xml.len() as u64 <= MAX_PLIST_BYTES);
        atomic(&plist_path, initial_xml.as_bytes(), 0o600).unwrap();

        let expanded_path = format!("/opt/homebrew/bin:{}", "p".repeat(1500));
        let err = prepare_updated_plist(
            &plist_path,
            uid,
            NODE,
            &sample_argv(),
            &expanded_path,
            Path::new("/private/log"),
            true,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            Error::Config("launch agent plist exceeds maximum supported size")
        ));
        assert_eq!(fs::read(&plist_path).unwrap(), initial_xml.as_bytes());

        // Existing valid XML plist where XML escaping of '>' expands output past MAX_PLIST_BYTES:
        // fail closed before bootout/write so consecutive updates never lose data.
        let gt_path = dir.path().join("gt_expand.plist");
        let gt_xml = format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>EXTRA</key><string>{}</string><key>KITE_TAILSCALE_SOCKET</key><string>/var/run/tailscaled.socket</string></dict></dict></plist>",
            ">".repeat(20_000)
        );
        assert!(gt_xml.len() as u64 <= MAX_PLIST_BYTES);
        atomic(&gt_path, gt_xml.as_bytes(), 0o600).unwrap();
        let err = prepare_updated_plist(
            &gt_path,
            uid,
            NODE,
            &sample_argv(),
            "/usr/bin",
            Path::new("/private/log"),
            true,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            Error::Config("launch agent plist exceeds maximum supported size")
        ));
        assert_eq!(fs::read(&gt_path).unwrap(), gt_xml.as_bytes());

        // Existing valid XML plist exceeding MAX_PLIST_XML_NODES must fail closed.
        let many_path = dir.path().join("many_nodes.plist");
        let mut many_env = BTreeMap::new();
        for idx in 0..1100 {
            many_env.insert(format!("K{idx:04}"), "1".to_owned());
        }
        let many_xml = plist(
            NODE,
            &sample_argv(),
            &many_env,
            Path::new("/private/log"),
            true,
        );
        assert!(many_xml.len() as u64 <= MAX_PLIST_BYTES);
        atomic(&many_path, many_xml.as_bytes(), 0o600).unwrap();
        let err = prepare_updated_plist(
            &many_path,
            uid,
            NODE,
            &sample_argv(),
            "/usr/bin",
            Path::new("/private/log"),
            true,
        )
        .unwrap_err();
        assert!(matches!(
            err,
            Error::Config(
                "existing launch agent plist exceeds XML node limit; review before updating"
            )
        ));
        assert_eq!(fs::read(&many_path).unwrap(), many_xml.as_bytes());
    }

    #[test]
    fn missing_plist_initializes_while_invalid_or_binary_plist_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let uid = current_uid(dir.path());
        let refreshed_path = "/opt/homebrew/bin:/usr/bin";

        // Missing file (fresh install) succeeds and initializes with refreshed PATH.
        let missing = dir.path().join("missing.plist");
        let fresh_rendered = prepare_updated_plist(
            &missing,
            uid,
            NODE,
            &sample_argv(),
            refreshed_path,
            Path::new("/private/log"),
            true,
        )
        .unwrap();
        assert_eq!(
            parse_plist_environment(&fresh_rendered).unwrap(),
            BTreeMap::from([("PATH".to_owned(), refreshed_path.to_owned())])
        );

        // Valid plist without EnvironmentVariables key succeeds and populates refreshed PATH.
        let no_env = dir.path().join("no_env.plist");
        atomic(
            &no_env,
            b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key><string>io.github.wenshiqi0.kite.node</string></dict></plist>",
            0o600,
        )
        .unwrap();
        let rendered_no_env = prepare_updated_plist(
            &no_env,
            uid,
            NODE,
            &sample_argv(),
            refreshed_path,
            Path::new("/private/log"),
            true,
        )
        .unwrap();
        assert_eq!(
            parse_plist_environment(&rendered_no_env).unwrap(),
            BTreeMap::from([("PATH".to_owned(), refreshed_path.to_owned())])
        );

        // Valid binary plist (verified with `plutil -lint`) must fail closed and remain intact on disk.
        let binary = dir.path().join("binary.plist");
        let binary_bytes: &[u8] = b"bplist00\xd2\x01\x02\x03\x08_\x10\x14EnvironmentVariablesULabel\xd2\x04\x05\x06\x07_\x10\x15KITE_TAILSCALE_SOCKETTPATH_\x10\x1a/var/run/tailscaled.socketX/old/bin_\x10\x1dio.github.wenshiqi0.kite.node\x08\r$*/GLir\x00\x00\x00\x00\x00\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\t\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x92";
        atomic(&binary, binary_bytes, 0o600).unwrap();
        assert!(matches!(
            prepare_updated_plist(
                &binary,
                uid,
                NODE,
                &sample_argv(),
                refreshed_path,
                Path::new("/private/log"),
                true,
            ),
            Err(Error::Config(
                "existing launch agent plist is binary; convert to XML before updating"
            ))
        ));
        assert_eq!(fs::read(&binary).unwrap(), binary_bytes);

        // Corrupt / malformed / non-UTF-8 / non-plist / XXE / invalid env entries all fail closed.
        let cases: &[(&str, &[u8])] = &[
            ("empty", b""),
            ("malformed_xml", b"<plist><dict><key>EnvironmentVariables"),
            ("invalid_utf8", &[0xff, 0xfe, 0x00, 0x01]),
            ("wrong_root", b"<?xml version=\"1.0\"?><dict/>"),
            (
                "odd_top_dict",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Label</key></dict></plist>",
            ),
            (
                "non_dict_env",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><string>bad</string></dict></plist>",
            ),
            (
                "odd_env_dict",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>ONLY_KEY</key></dict></dict></plist>",
            ),
            (
                "non_string_env_val",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>PORT</key><integer>49940</integer></dict></dict></plist>",
            ),
            (
                "invalid_env_key_equals",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>BAD=KEY</key><string>1</string></dict></dict></plist>",
            ),
            (
                "empty_env_key",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key></key><string>1</string></dict></dict></plist>",
            ),
            (
                "space_env_key",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>HAS SPACE</key><string>1</string></dict></dict></plist>",
            ),
            (
                "nested_env_val",
                b"<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>NESTED</key><string><inner/></string></dict></dict></plist>",
            ),
            (
                "xxe_entity",
                b"<?xml version=\"1.0\"?><!DOCTYPE plist [ <!ENTITY xxe SYSTEM \"file:///etc/passwd\"> ]><plist version=\"1.0\"><dict><key>EnvironmentVariables</key><dict><key>LEAK</key><string>&xxe;</string></dict></dict></plist>",
            ),
        ];
        for (name, payload) in cases {
            let path = dir.path().join(format!("{name}.plist"));
            atomic(&path, payload, 0o600).unwrap();
            assert!(
                prepare_updated_plist(
                    &path,
                    uid,
                    NODE,
                    &sample_argv(),
                    refreshed_path,
                    Path::new("/private/log"),
                    true,
                )
                .is_err(),
                "expected fail-closed error for invalid case `{name}`"
            );
            assert_eq!(
                fs::read(&path).unwrap(),
                *payload,
                "invalid plist `{name}` must remain untouched on disk"
            );
        }

        // Oversized regular file (> MAX_PLIST_BYTES) must fail closed and stay untouched.
        let oversized = dir.path().join("oversized.plist");
        let big = vec![b' '; (MAX_PLIST_BYTES + 1) as usize];
        atomic(&oversized, &big, 0o600).unwrap();
        assert!(matches!(
            read_existing_plist_env(&oversized, uid),
            Err(Error::Config(
                "existing launch agent plist exceeds size limit; review before updating"
            ))
        ));
        assert_eq!(fs::read(&oversized).unwrap(), big);
    }

    #[test]
    fn existing_plist_enforces_file_safety_boundaries() {
        let dir = tempfile::tempdir().unwrap();
        let uid = current_uid(dir.path());
        let valid_xml = br#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>EnvironmentVariables</key><dict><key>KITE_TAILSCALE_SOCKET</key><string>/var/run/tailscaled.socket</string></dict></dict></plist>"#;

        // Symlink to a valid file must be rejected without reading through it.
        let target = dir.path().join("target.plist");
        atomic(&target, valid_xml, 0o600).unwrap();
        let link = dir.path().join("symlink.plist");
        symlink(&target, &link).unwrap();
        assert!(matches!(
            read_existing_plist_env(&link, uid),
            Err(Error::Config(
                "existing launch agent plist must be a user-owned regular file"
            ))
        ));

        // Dangling symlink must also be rejected.
        let dangling = dir.path().join("dangling.plist");
        symlink(dir.path().join("does-not-exist"), &dangling).unwrap();
        assert!(matches!(
            read_existing_plist_env(&dangling, uid),
            Err(Error::Config(
                "existing launch agent plist must be a user-owned regular file"
            ))
        ));

        // Directory at plist path must be rejected.
        let subdir = dir.path().join("dir.plist");
        fs::create_dir(&subdir).unwrap();
        assert!(matches!(
            read_existing_plist_env(&subdir, uid),
            Err(Error::Config(
                "existing launch agent plist must be a user-owned regular file"
            ))
        ));

        // Foreign owner UID must be rejected.
        assert!(matches!(
            read_existing_plist_env(&target, uid.wrapping_add(1)),
            Err(Error::Config(
                "existing launch agent plist must be user-owned"
            ))
        ));

        // Group-writable and world-writable files must be rejected.
        let group_writable = dir.path().join("group_writable.plist");
        atomic(&group_writable, valid_xml, 0o600).unwrap();
        fs::set_permissions(&group_writable, fs::Permissions::from_mode(0o660)).unwrap();
        assert!(matches!(
            read_existing_plist_env(&group_writable, uid),
            Err(Error::Config(
                "existing launch agent plist must not be writable by group or others"
            ))
        ));

        let world_writable = dir.path().join("world_writable.plist");
        atomic(&world_writable, valid_xml, 0o600).unwrap();
        fs::set_permissions(&world_writable, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(matches!(
            read_existing_plist_env(&world_writable, uid),
            Err(Error::Config(
                "existing launch agent plist must not be writable by group or others"
            ))
        ));

        // User-owned 0644 (e.g., operator edited with default umask 0022) is readable.
        let user_edited = dir.path().join("user_edited.plist");
        atomic(&user_edited, valid_xml, 0o600).unwrap();
        fs::set_permissions(&user_edited, fs::Permissions::from_mode(0o644)).unwrap();
        let preserved = read_existing_plist_env(&user_edited, uid).unwrap();
        assert_eq!(
            preserved.get("KITE_TAILSCALE_SOCKET").map(String::as_str),
            Some("/var/run/tailscaled.socket")
        );
    }

    #[test]
    fn install_cli_symlinks_creates_kite_alias_and_preserves_regular_files() {
        let dir = tempfile::tempdir().unwrap();
        let bin = dir.path().join("bin");
        let installed = dir.path().join("installed");
        fs::create_dir_all(&installed).unwrap();

        install_cli_symlinks(&bin, &installed).unwrap();
        assert_eq!(
            fs::read_link(bin.join("kite-node")).unwrap(),
            installed.join("kite-node")
        );
        assert_eq!(
            fs::read_link(bin.join("kite")).unwrap(),
            Path::new("kite-node")
        );

        // Re-running updates symlinks atomically without leaving `.pending` leftovers.
        let installed2 = dir.path().join("installed2");
        fs::create_dir_all(&installed2).unwrap();
        install_cli_symlinks(&bin, &installed2).unwrap();
        assert_eq!(
            fs::read_link(bin.join("kite-node")).unwrap(),
            installed2.join("kite-node")
        );
        assert_eq!(
            fs::read_link(bin.join("kite")).unwrap(),
            Path::new("kite-node")
        );
        assert!(!bin.join("kite.pending").exists());
        assert!(!bin.join("kite-node.pending").exists());

        // If the user has a regular file at `~/.local/bin/kite`, do not clobber it.
        fs::remove_file(bin.join("kite")).unwrap();
        fs::write(bin.join("kite"), b"user-script").unwrap();
        install_cli_symlinks(&bin, &installed2).unwrap();
        assert!(
            !fs::symlink_metadata(bin.join("kite"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(fs::read(bin.join("kite")).unwrap(), b"user-script");
    }
}
