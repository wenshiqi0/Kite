//! Self-hosted Outline knowledge stack lifecycle (Shared Memory v2, RFC 0039):
//! - `root-bootstrap`: Debian/Ubuntu Docker Engine + Compose + `tailscale serve` HTTPS reverse proxy
//! - `deploy`: `.env` + `compose.yaml` generation, `docker compose pull && up -d`, health check
//! - `import-knowledge`: pure-Rust idempotent Markdown/YAML-frontmatter importer to Outline API
//! - `configure-mcp` & `mcp`: native stdio MCP server (`list_index` / `search` / `read` / `submit` / `deprecate`) with local CJK BM25 hybrid index
//! - `sync-index` & `dream`: local index refresh and offline memory consolidation audit/prompt generator
//! - `auto-dream`: multi-host incremental session harvesting, headless consolidation, and systemd timer lifecycle

pub mod auto_dream;
pub mod dream;
pub mod index;
pub mod mcp;
pub mod schema;

pub use auto_dream::{
    AUTO_DREAM_SERVICE_UNIT, AUTO_DREAM_TIMER_UNIT, AutoDreamConfig, AutoDreamInstallOptions,
    AutoDreamRunOptions, AutoDreamRunner, AutoDreamWritePolicy, DEFAULT_AUTO_DREAM_INTERVAL_HOURS,
    DEFAULT_AUTO_DREAM_LOOKBACK_HOURS, DEFAULT_AUTO_DREAM_MAX_SESSIONS,
    DEFAULT_AUTO_DREAM_MIN_SESSIONS, DEFAULT_AUTO_DREAM_TIMEOUT_SECS, inspect_auto_dream_status,
    install_auto_dream, run_auto_dream, uninstall_auto_dream,
};

pub use dream::{
    DEFAULT_STALE_STATE_DAYS, DEFAULT_STALE_VERIFIED_DAYS, DreamOptions, SyncIndexOptions,
    run_dream, sync_index,
};
pub use mcp::{run_mcp_stdio, run_mcp_stdio_with_paths};
pub use schema::{
    KnowledgeKind, KnowledgeMetadata, KnowledgeStatus, ParsedKnowledgeEntry, ParsedOutlineDoc,
    extract_knowledge_id_marker, format_knowledge_markdown, format_knowledge_markdown_v2,
    parse_knowledge_file, parse_outline_markdown, parse_yaml_frontmatter, utc_now_iso8601,
};

use crate::{
    Result, SetupError, atomic_write, current_username, find_in_path, http_get_bytes,
    http_post_json, is_root, random_hex, run_cmd, run_cmd_streaming, sha256_file,
    tailscale::{inspect_tailscale, run_privileged, shell_single_quote},
    user_home,
};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    env, fs,
    path::{Path, PathBuf},
    thread,
    time::{Duration, Instant},
};

pub const DEFAULT_OUTLINE_PORT: u16 = 3030;
const ROOT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[derive(Debug, Clone)]
pub struct OutlineDeployOptions {
    pub dir: PathBuf,
    pub url: Option<String>,
    pub port: u16,
    pub google_client_id: Option<String>,
    pub google_client_secret: Option<String>,
    pub admin_email: Option<String>,
    pub team_name: String,
    pub skip_root: bool,
}

#[derive(Debug, Serialize)]
pub struct OutlineDeployReport {
    pub dir: String,
    pub url: String,
    pub local_health_url: String,
    pub local_healthy: bool,
    pub https_healthy: bool,
    pub seeded_admin: Option<String>,
}

#[derive(Debug, Clone)]
pub struct ImportKnowledgeOptions {
    pub entries_dir: PathBuf,
    pub url: String,
    pub api_key: String,
    pub dry_run: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutlineMcpConfig {
    pub url: String,
    #[serde(rename = "apiKey")]
    pub api_key: String,
}

pub(crate) trait OutlineBackend {
    fn base_url(&self) -> &str;
    fn rpc(&self, method: &str, payload: &Value) -> Result<Value>;
    fn paginate(&self, method: &str, extra: Option<&Map<String, Value>>) -> Result<Vec<Value>>;

    fn ensure_collection(&self, project: &str) -> Result<String> {
        let cols = self.paginate("collections.list", None)?;
        for col in &cols {
            if col
                .get("name")
                .and_then(Value::as_str)
                .is_some_and(|n| n.trim().eq_ignore_ascii_case(project))
                && let Some(id) = col.get("id").and_then(Value::as_str)
            {
                return Ok(id.to_string());
            }
        }
        let created = self.rpc(
            "collections.create",
            &json!({
                "name": project,
                "description": format!("Shared knowledge collection for project `{project}`"),
                "permission": "read_write",
            }),
        )?;
        created
            .get("data")
            .and_then(|d| d.get("id"))
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .ok_or_else(|| SetupError::Http("collections.create missing data.id".into()))
    }
}

pub(crate) struct OutlineApiClient {
    pub(crate) base_url: String,
    api_key: String,
}

impl OutlineApiClient {
    pub(crate) fn new(base_url: &str, api_key: &str) -> Self {
        Self {
            base_url: base_url.trim_end_matches('/').to_string(),
            api_key: api_key.trim().to_string(),
        }
    }
}

impl OutlineBackend for OutlineApiClient {
    fn base_url(&self) -> &str {
        &self.base_url
    }

    fn rpc(&self, method: &str, payload: &Value) -> Result<Value> {
        let url = format!("{}/api/{method}", self.base_url);
        let resp = http_post_json(&url, &self.api_key, payload)?;
        if resp.get("ok") == Some(&Value::Bool(false)) {
            return Err(SetupError::Http(format!(
                "Outline API `{method}` returned error: {resp}"
            )));
        }
        Ok(resp)
    }

    fn paginate(&self, method: &str, extra: Option<&Map<String, Value>>) -> Result<Vec<Value>> {
        let mut items = Vec::new();
        let mut offset = 0usize;
        let limit = 100usize;
        loop {
            let mut body = extra.cloned().unwrap_or_default();
            body.insert("offset".into(), json!(offset));
            body.insert("limit".into(), json!(limit));
            let resp = self.rpc(method, &Value::Object(body))?;
            let batch = resp
                .get("data")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let count = batch.len();
            items.extend(batch);
            let has_next = resp
                .get("pagination")
                .and_then(|p| p.get("nextPath"))
                .and_then(Value::as_str)
                .is_some_and(|s| !s.is_empty());
            if count == 0 || !has_next {
                break;
            }
            offset += count;
        }
        Ok(items)
    }
}

pub fn render_compose_yaml(host_port: u16) -> String {
    format!(
        r#"services:
  outline-perms:
    image: alpine:3.20
    command: ["sh", "-c", "mkdir -p /var/lib/outline/data && chown -R 1001:1001 /var/lib/outline/data"]
    volumes:
      - outline-data:/var/lib/outline/data
    restart: "no"

  postgres:
    image: postgres:16-alpine
    restart: unless-stopped
    environment:
      POSTGRES_DB: outline
      POSTGRES_USER: outline
      POSTGRES_PASSWORD: ${{POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in .env}}
    volumes:
      - postgres-data:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U outline -d outline"]
      interval: 5s
      timeout: 5s
      retries: 10

  redis:
    image: redis:7-alpine
    command: ["redis-server", "--appendonly", "yes"]
    restart: unless-stopped
    volumes:
      - redis-data:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 5s
      timeout: 3s
      retries: 10

  outline:
    image: docker.getoutline.com/outlinewiki/outline:latest
    restart: unless-stopped
    ports:
      - "127.0.0.1:{host_port}:3000"
    env_file:
      - .env
    volumes:
      - outline-data:/var/lib/outline/data
    depends_on:
      outline-perms:
        condition: service_completed_successfully
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy

volumes:
  outline-data:
  postgres-data:
  redis-data:
"#
    )
}

fn parse_os_release(text: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            let clean = v.trim().trim_matches('"').trim_matches('\'').to_string();
            map.insert(k.trim().to_string(), clean);
        }
    }
    map
}

pub fn root_bootstrap(target_user: &str, upstream_port: u16) -> Result<Value> {
    if !is_root() {
        return Err(SetupError::Config(
            "`outline root-bootstrap` must run as root".into(),
        ));
    }
    let root_env = [
        ("PATH", ROOT_PATH),
        ("DEBIAN_FRONTEND", "noninteractive"),
        ("LC_ALL", "C"),
    ];

    if run_cmd("id", &[target_user], &root_env, None).is_err() {
        return Err(SetupError::Config(format!(
            "target user `{target_user}` does not exist"
        )));
    }

    if run_cmd("dpkg", &["-s", "ca-certificates", "curl"], &root_env, None).is_err() {
        eprintln!("==> [1/4] Installing ca-certificates and curl...");
        run_cmd_streaming("apt-get", &["update"], &root_env, None)?;
        run_cmd_streaming(
            "apt-get",
            &[
                "install",
                "-y",
                "--no-install-recommends",
                "ca-certificates",
                "curl",
            ],
            &root_env,
            None,
        )?;
    }

    let docker_ready = run_cmd("docker", &["--version"], &root_env, None).is_ok()
        && run_cmd("docker", &["compose", "version"], &root_env, None).is_ok();

    if !docker_ready {
        let os_rel = parse_os_release(&fs::read_to_string("/etc/os-release")?);
        let distro = os_rel.get("ID").map(String::as_str).unwrap_or("");
        if !matches!(distro, "debian" | "ubuntu") {
            return Err(SetupError::Config(format!(
                "automatic Docker apt installation supports Debian/Ubuntu (got ID=`{distro}`)"
            )));
        }
        let codename = os_rel
            .get("VERSION_CODENAME")
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                SetupError::Config("missing VERSION_CODENAME in /etc/os-release".into())
            })?
            .clone();
        let arch = run_cmd("dpkg", &["--print-architecture"], &root_env, None)?
            .stdout_str()
            .trim()
            .to_string();

        eprintln!(
            "==> [2/4] Configuring Docker official GPG key and {distro}/{codename} ({arch}) apt source..."
        );
        let gpg_url = format!("https://download.docker.com/linux/{distro}/gpg");
        let gpg_bytes = http_get_bytes(&gpg_url, None)?;
        let gpg_text = String::from_utf8_lossy(&gpg_bytes);
        if !gpg_text
            .trim_start()
            .starts_with("-----BEGIN PGP PUBLIC KEY BLOCK-----")
        {
            return Err(SetupError::Config(format!(
                "downloaded key from {gpg_url} did not start with ASCII-armored PGP header"
            )));
        }
        fs::create_dir_all("/etc/apt/keyrings")?;
        atomic_write(Path::new("/etc/apt/keyrings/docker.asc"), &gpg_bytes, 0o644)?;

        let sources = format!(
            "Types: deb\n\
URIs: https://download.docker.com/linux/{distro}\n\
Suites: {codename}\n\
Components: stable\n\
Architectures: {arch}\n\
Signed-By: /etc/apt/keyrings/docker.asc\n"
        );
        atomic_write(
            Path::new("/etc/apt/sources.list.d/docker.sources"),
            sources.as_bytes(),
            0o644,
        )?;

        eprintln!("==> [3/4] Installing Docker Engine and Compose plugin...");
        run_cmd_streaming("apt-get", &["update"], &root_env, None)?;
        run_cmd_streaming(
            "apt-get",
            &[
                "install",
                "-y",
                "docker-ce",
                "docker-ce-cli",
                "containerd.io",
                "docker-buildx-plugin",
                "docker-compose-plugin",
            ],
            &root_env,
            None,
        )?;
    }

    run_cmd("systemctl", &["enable", "--now", "docker"], &root_env, None)?;
    run_cmd("usermod", &["-aG", "docker", target_user], &root_env, None)?;

    let upstream = format!("http://127.0.0.1:{upstream_port}");
    eprintln!("==> [4/4] Configuring Tailscale HTTPS serve (-> {upstream})...");
    run_cmd(
        "tailscale",
        &["serve", "--bg", "--yes", "--https=443", &upstream],
        &root_env,
        None,
    )?;

    let docker_ver = run_cmd("docker", &["--version"], &root_env, None)?
        .stdout_str()
        .trim()
        .to_string();
    let compose_ver = run_cmd("docker", &["compose", "version"], &root_env, None)?
        .stdout_str()
        .trim()
        .to_string();
    let serve_status = run_cmd("tailscale", &["serve", "status"], &root_env, None)?
        .stdout_str()
        .trim()
        .to_string();

    let sunshine_input = if !Path::new("/etc/udev/rules.d/60-kite-sunshine.rules").exists()
        && !Path::new("/etc/udev/rules.d/85-kite-sunshine.rules").exists()
    {
        crate::sunshine::root_bootstrap_sunshine(target_user, false).ok()
    } else {
        None
    };

    Ok(json!({
        "ok": true,
        "docker": docker_ver,
        "compose": compose_ver,
        "userAddedToDockerGroup": target_user,
        "tailscaleServe": serve_status,
        "sunshineInput": sunshine_input,
    }))
}

fn parse_env_file(text: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = trimmed.split_once('=') {
            map.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    map
}

fn is_placeholder(val: Option<&String>) -> bool {
    match val.map(|s| s.as_str()) {
        None | Some("") => true,
        Some(v) => v.starts_with("__") && v.ends_with("__"),
    }
}

pub fn build_outline_env(
    existing_text: Option<&str>,
    url: &str,
    google_client_id: Option<&str>,
    google_client_secret: Option<&str>,
) -> Result<String> {
    let existing = existing_text.map(parse_env_file).unwrap_or_default();

    let secret_key = if !is_placeholder(existing.get("SECRET_KEY")) {
        existing["SECRET_KEY"].clone()
    } else {
        random_hex(32)?
    };
    let utils_secret = if !is_placeholder(existing.get("UTILS_SECRET")) {
        existing["UTILS_SECRET"].clone()
    } else {
        random_hex(32)?
    };
    let pg_password = if !is_placeholder(existing.get("POSTGRES_PASSWORD")) {
        existing["POSTGRES_PASSWORD"].clone()
    } else {
        random_hex(24)?
    };

    let client_id = google_client_id
        .filter(|s| !s.trim().is_empty())
        .map(ToString::to_string)
        .or_else(|| {
            existing
                .get("GOOGLE_CLIENT_ID")
                .filter(|v| !is_placeholder(Some(v)))
                .cloned()
        })
        .unwrap_or_else(|| "__YOUR_GOOGLE_OAUTH_CLIENT_ID__".to_string());

    let client_secret = google_client_secret
        .filter(|s| !s.trim().is_empty())
        .map(ToString::to_string)
        .or_else(|| {
            existing
                .get("GOOGLE_CLIENT_SECRET")
                .filter(|v| !is_placeholder(Some(v)))
                .cloned()
        })
        .unwrap_or_else(|| "__YOUR_GOOGLE_OAUTH_CLIENT_SECRET__".to_string());

    Ok(format!(
        "NODE_ENV=production\n\
URL={url}\n\
PORT=3000\n\
FORCE_HTTPS=false\n\
DEFAULT_LANGUAGE=zh_CN\n\
RATE_LIMITER_ENABLED=false\n\
\n\
SECRET_KEY={secret_key}\n\
UTILS_SECRET={utils_secret}\n\
\n\
POSTGRES_PASSWORD={pg_password}\n\
DATABASE_URL=postgres://outline:{pg_password}@postgres:5432/outline\n\
PGSSLMODE=disable\n\
REDIS_URL=redis://redis:6379\n\
\n\
FILE_STORAGE=local\n\
FILE_STORAGE_LOCAL_ROOT_DIR=/var/lib/outline/data\n\
FILE_STORAGE_UPLOAD_MAX_SIZE=26214400\n\
\n\
GOOGLE_CLIENT_ID={client_id}\n\
GOOGLE_CLIENT_SECRET={client_secret}\n"
    ))
}

fn needs_root_bootstrap(port: u16) -> bool {
    let has_docker = find_in_path("docker", &[]).is_some()
        && run_cmd("docker", &["compose", "version"], &[], None).is_ok();
    if !has_docker {
        return true;
    }
    let expected_upstream = format!("127.0.0.1:{port}");
    let has_serve = run_cmd("tailscale", &["serve", "status"], &[], None)
        .ok()
        .is_some_and(|o| o.stdout_str().contains(&expected_upstream));
    !has_serve
}

fn run_docker_compose(dir: &Path, subargs: &[&str]) -> Result<()> {
    if run_cmd("docker", &["info"], &[], None).is_ok() {
        let mut args = vec!["compose"];
        args.extend_from_slice(subargs);
        return run_cmd_streaming("docker", &args, &[], Some(dir));
    }
    if find_in_path("sg", &[]).is_some() {
        let mut quoted = vec![String::from("docker"), String::from("compose")];
        for a in subargs {
            quoted.push(shell_single_quote(a));
        }
        let cmdline = format!(
            "cd {} && {}",
            shell_single_quote(&dir.to_string_lossy()),
            quoted.join(" ")
        );
        return run_cmd_streaming("sg", &["docker", "-c", &cmdline], &[], Some(dir));
    }
    let mut args = vec!["compose"];
    args.extend_from_slice(subargs);
    run_cmd_streaming("docker", &args, &[], Some(dir))
}

fn wait_for_http_ok(url: &str, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if run_cmd(
            "curl",
            &["-fsS", "--connect-timeout", "3", "--max-time", "5", url],
            &[],
            None,
        )
        .is_ok()
        {
            return true;
        }
        thread::sleep(Duration::from_secs(2));
    }
    false
}

fn run_docker_compose_capture(dir: &Path, subargs: &[&str]) -> Result<Vec<u8>> {
    if run_cmd("docker", &["info"], &[], None).is_ok() {
        let compose_path = dir.join("compose.yaml");
        let compose_str = compose_path.to_string_lossy().into_owned();
        let mut args = vec!["compose", "-f", compose_str.as_str()];
        args.extend_from_slice(subargs);
        return Ok(run_cmd("docker", &args, &[], None)?.stdout);
    }
    if find_in_path("sg", &[]).is_some() {
        let mut quoted = vec![String::from("docker"), String::from("compose")];
        for a in subargs {
            quoted.push(shell_single_quote(a));
        }
        let cmdline = format!(
            "cd {} && {}",
            shell_single_quote(&dir.to_string_lossy()),
            quoted.join(" ")
        );
        return Ok(run_cmd("sg", &["docker", "-c", &cmdline], &[], None)?.stdout);
    }
    let compose_path = dir.join("compose.yaml");
    let compose_str = compose_path.to_string_lossy().into_owned();
    let mut args = vec!["compose", "-f", compose_str.as_str()];
    args.extend_from_slice(subargs);
    Ok(run_cmd("docker", &args, &[], None)?.stdout)
}

fn extract_tagged_json(stdout: &[u8]) -> Result<Value> {
    let text = String::from_utf8_lossy(stdout);
    for line in text.lines().rev() {
        if let Some(rest) = line.trim().strip_prefix("__KITE_JSON__:") {
            return Ok(serde_json::from_str(rest)?);
        }
    }
    Err(SetupError::Config(format!(
        "missing __KITE_JSON__ payload in container stdout: {}",
        text.trim()
    )))
}

pub fn seed_outline_admin_workspace(
    deploy_dir: &Path,
    admin_email: &str,
    display_name: Option<&str>,
    team_name: &str,
) -> Result<String> {
    let js = r#"
require("./build/server/storage/database");
const { sequelize } = require("./build/server/storage/database");
const { Team, User, AuthenticationProvider } = require("./build/server/models");
const { UserRole } = require("./build/shared/types");
const { createContext } = require("./build/server/context");
const teamCreator = require("./build/server/commands/teamCreator").default;

(async () => {
  const email = process.env.KITE_ADMIN_EMAIL.trim().toLowerCase();
  const displayName = (process.env.KITE_ADMIN_NAME || "").trim() || email.split("@")[0];
  const teamName = (process.env.KITE_TEAM_NAME || "").trim() || "Shared Knowledge";

  let team = await Team.findOne({ order: [["createdAt", "ASC"]] });
  if (!team) {
    team = await sequelize.transaction((transaction) =>
      teamCreator(createContext({ transaction }), {
        name: teamName,
        subdomain: "knowledge",
        authenticationProviders: [{ name: "google", providerId: "" }],
      })
    );
  } else {
    const authP = await AuthenticationProvider.findOne({
      where: { teamId: team.id, name: "google" },
    });
    if (!authP) {
      await team.$create("authenticationProvider", { name: "google", providerId: "" });
    }
  }

  let user = await User.findOne({ where: { teamId: team.id, email } });
  if (!user) {
    user = await sequelize.transaction((transaction) =>
      User.createWithCtx(
        createContext({ transaction }),
        {
          name: displayName,
          email,
          role: UserRole.Admin,
          language: "zh_CN",
          teamId: team.id,
        }
      )
    );
  } else if (user.role !== UserRole.Admin) {
    await user.update({ role: UserRole.Admin });
  }

  console.log("__KITE_JSON__:" + JSON.stringify({ email: user.email, teamId: team.id }));
  process.exit(0);
})().catch((err) => { console.error(err); process.exit(1); });
"#;
    let email_env = format!("KITE_ADMIN_EMAIL={}", admin_email.trim());
    let name_env = format!(
        "KITE_ADMIN_NAME={}",
        display_name.unwrap_or_default().trim()
    );
    let team_env = format!("KITE_TEAM_NAME={}", team_name.trim());
    let stdout = run_docker_compose_capture(
        deploy_dir,
        &[
            "exec", "-T", "-e", &email_env, "-e", &name_env, "-e", &team_env, "outline", "node",
            "-e", js,
        ],
    )?;
    let val = extract_tagged_json(&stdout)?;
    Ok(val
        .get("email")
        .and_then(Value::as_str)
        .unwrap_or(admin_email)
        .to_string())
}

pub fn deploy_outline(options: &OutlineDeployOptions) -> Result<OutlineDeployReport> {
    let ts = inspect_tailscale()?;
    let resolved_url = if let Some(ref u) = options.url {
        u.trim_end_matches('/').to_string()
    } else if let Some(domain) = ts.cert_domains.first() {
        format!("https://{domain}")
    } else if !ts.self_dns_name.is_empty() {
        format!("https://{}", ts.self_dns_name)
    } else {
        return Err(SetupError::Config(
            "could not determine Tailscale HTTPS domain; pass `--url https://<host>.<tailnet>.ts.net` or enable HTTPS Certificates in Tailscale DNS settings".into(),
        ));
    };

    if !options.skip_root && needs_root_bootstrap(options.port) {
        let exe = env::current_exe()?;
        let user = current_username();
        let port_str = options.port.to_string();
        run_privileged(
            &exe,
            &[
                "outline",
                "root-bootstrap",
                "--user",
                &user,
                "--upstream-port",
                &port_str,
            ],
            "Installing Docker Engine & configuring Tailscale HTTPS reverse proxy",
        )?;
    }

    fs::create_dir_all(&options.dir)?;
    let compose_path = options.dir.join("compose.yaml");
    atomic_write(
        &compose_path,
        render_compose_yaml(options.port).as_bytes(),
        0o644,
    )?;

    let env_path = options.dir.join(".env");
    let existing_env = fs::read_to_string(&env_path).ok();
    let new_env = build_outline_env(
        existing_env.as_deref(),
        &resolved_url,
        options.google_client_id.as_deref(),
        options.google_client_secret.as_deref(),
    )?;
    atomic_write(&env_path, new_env.as_bytes(), 0o600)?;

    let parsed_env = parse_env_file(&new_env);
    if is_placeholder(parsed_env.get("GOOGLE_CLIENT_ID"))
        || is_placeholder(parsed_env.get("GOOGLE_CLIENT_SECRET"))
    {
        return Err(SetupError::Config(format!(
            "`.env` generated at {}, but GOOGLE_CLIENT_ID / GOOGLE_CLIENT_SECRET are not set yet; pass `--google-client-id` and `--google-client-secret` (callback: {resolved_url}/auth/google.callback)",
            env_path.display()
        )));
    }

    eprintln!(
        "==> Pulling and starting Outline containers in {}...",
        options.dir.display()
    );
    run_docker_compose(&options.dir, &["pull"])?;
    run_docker_compose(&options.dir, &["up", "-d"])?;

    let local_health_url = format!("http://127.0.0.1:{}/_health", options.port);
    eprintln!("==> Waiting for Outline local health ({local_health_url})...");
    let local_healthy = wait_for_http_ok(&local_health_url, Duration::from_secs(120));
    if !local_healthy {
        return Err(SetupError::Config(format!(
            "Outline did not become healthy at {local_health_url} within 120s; inspect `docker compose -f {} logs outline`",
            compose_path.display()
        )));
    }

    let https_health_url = format!("{resolved_url}/_health");
    eprintln!("==> Verifying Tailscale HTTPS endpoint ({https_health_url})...");
    let https_healthy = wait_for_http_ok(&https_health_url, Duration::from_secs(45));

    let candidate_admin = options
        .admin_email
        .clone()
        .filter(|s| s.contains('@'))
        .or_else(|| ts.self_login_name.clone().filter(|s| s.contains('@')));
    let seeded_admin = if let Some(ref email) = candidate_admin {
        eprintln!(
            "==> Provisioning Outline workspace `{}` & Admin account ({email})...",
            options.team_name
        );
        Some(seed_outline_admin_workspace(
            &options.dir,
            email,
            ts.self_display_name.as_deref(),
            &options.team_name,
        )?)
    } else {
        None
    };

    Ok(OutlineDeployReport {
        dir: options.dir.to_string_lossy().into_owned(),
        url: resolved_url,
        local_health_url,
        local_healthy,
        https_healthy,
        seeded_admin,
    })
}

pub fn import_knowledge(options: &ImportKnowledgeOptions) -> Result<Value> {
    let mut md_files: Vec<PathBuf> = fs::read_dir(&options.entries_dir)?
        .filter_map(|e| e.ok().map(|x| x.path()))
        .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("md"))
        .collect();
    md_files.sort();
    if md_files.is_empty() {
        return Err(SetupError::Config(format!(
            "no `.md` files found in {}",
            options.entries_dir.display()
        )));
    }

    let mut by_project: BTreeMap<String, Vec<ParsedKnowledgeEntry>> = BTreeMap::new();
    let mut published_count = 0usize;
    let mut draft_count = 0usize;
    for path in &md_files {
        let entry = parse_knowledge_file(path)?;
        if entry.publish {
            published_count += 1;
        } else {
            draft_count += 1;
        }
        by_project
            .entry(entry.project.clone())
            .or_default()
            .push(entry);
    }

    if options.dry_run {
        let col_counts: BTreeMap<String, usize> = by_project
            .iter()
            .map(|(k, v)| (k.clone(), v.len()))
            .collect();
        return Ok(json!({
            "dryRun": true,
            "totalEntries": md_files.len(),
            "collections": col_counts,
            "published": published_count,
            "drafts": draft_count,
        }));
    }

    if options.api_key.trim().is_empty() && !options.dry_run {
        if let Ok(saved) = load_outline_mcp_config(None) {
            let mut merged = options.clone();
            if merged.url.trim().is_empty() {
                merged.url = saved.url;
            }
            merged.api_key = saved.api_key;
            return import_knowledge(&merged);
        }
        return Err(SetupError::Config(
            "missing Outline API key; pass `--api-key ol_api_...`, set OUTLINE_API_KEY, or run `kite-setup outline create-api-key --configure-mcp`".into(),
        ));
    }

    let client = OutlineApiClient::new(&options.url, &options.api_key);
    let existing_cols = client.paginate("collections.list", None)?;
    let mut col_map: HashMap<String, String> = HashMap::new();
    for c in existing_cols {
        if let (Some(name), Some(id)) = (
            c.get("name").and_then(Value::as_str),
            c.get("id").and_then(Value::as_str),
        ) {
            col_map.insert(name.trim().to_ascii_lowercase(), id.to_string());
        }
    }

    let all_drafts = client
        .paginate("documents.drafts", None)
        .unwrap_or_default();
    let mut created = 0usize;
    let mut updated = 0usize;
    let mut deduplicated = 0usize;

    for (project, entries) in &by_project {
        let col_id = if let Some(id) = col_map.get(&project.to_ascii_lowercase()) {
            id.clone()
        } else {
            let res = client.rpc(
                "collections.create",
                &json!({
                    "name": project,
                    "description": format!("Shared knowledge collection for project `{project}`"),
                    "permission": "read_write",
                }),
            )?;
            let id = res["data"]["id"]
                .as_str()
                .ok_or_else(|| SetupError::Http("collections.create missing data.id".into()))?
                .to_string();
            col_map.insert(project.to_ascii_lowercase(), id.clone());
            id
        };

        let mut filter = Map::new();
        filter.insert("collectionId".into(), json!(col_id));
        filter.insert("statusFilter".into(), json!(["published", "draft"]));
        let docs = client.paginate("documents.list", Some(&filter))?;
        let mut known_by_kid: HashMap<String, String> = HashMap::new();
        let mut seen_doc_ids = std::collections::HashSet::new();
        for doc in docs.iter().chain(
            all_drafts
                .iter()
                .filter(|d| d.get("collectionId").and_then(Value::as_str) == Some(col_id.as_str())),
        ) {
            if let (Some(doc_id), Some(text)) = (
                doc.get("id").and_then(Value::as_str),
                doc.get("text").and_then(Value::as_str),
            ) {
                if !seen_doc_ids.insert(doc_id.to_string()) {
                    continue;
                }
                if let Some(kid) = extract_knowledge_id_marker(text) {
                    if let std::collections::hash_map::Entry::Vacant(e) = known_by_kid.entry(kid) {
                        e.insert(doc_id.to_string());
                    } else if client
                        .rpc("documents.delete", &json!({ "id": doc_id }))
                        .is_ok()
                    {
                        deduplicated += 1;
                    }
                }
            }
        }

        for entry in entries {
            if let Some(existing_doc_id) = known_by_kid.get(&entry.id) {
                client.rpc(
                    "documents.update",
                    &json!({
                        "id": existing_doc_id,
                        "title": entry.display_title,
                        "text": entry.formatted_markdown,
                        "publish": entry.publish,
                    }),
                )?;
                updated += 1;
            } else {
                client.rpc(
                    "documents.create",
                    &json!({
                        "collectionId": col_id,
                        "title": entry.display_title,
                        "text": entry.formatted_markdown,
                        "publish": entry.publish,
                    }),
                )?;
                created += 1;
            }
        }
    }

    Ok(json!({
        "ok": true,
        "collections": by_project.len(),
        "created": created,
        "updated": updated,
        "deduplicated": deduplicated,
    }))
}

pub fn upsert_codex_knowledge_mcp_toml(existing: &str, setup_cmd: &str) -> String {
    let escaped_cmd = setup_cmd.replace('\\', "\\\\").replace('"', "\\\"");
    let new_block = format!(
        "[mcp_servers.knowledge]\ncommand = \"{escaped_cmd}\"\nargs = [\"outline\", \"mcp\"]"
    );

    let mut out_lines: Vec<String> = Vec::new();
    let mut in_knowledge_section = false;
    let mut replaced = false;
    for line in existing.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with('[') && trimmed.ends_with(']') {
            if trimmed == "[mcp_servers.knowledge]" {
                in_knowledge_section = true;
                if !replaced {
                    out_lines.push(new_block.clone());
                    replaced = true;
                }
                continue;
            } else if in_knowledge_section {
                in_knowledge_section = false;
                out_lines.push(String::new());
            }
        }
        if !in_knowledge_section {
            out_lines.push(line.to_string());
        }
    }
    if !replaced {
        if !out_lines.is_empty() && !out_lines.last().is_some_and(String::is_empty) {
            out_lines.push(String::new());
        }
        out_lines.push(new_block);
    }
    format!("{}\n", out_lines.join("\n").trim_end())
}

pub fn create_api_key_from_container(
    deploy_dir: &Path,
    key_name: &str,
    auto_configure_mcp: bool,
) -> Result<Value> {
    let env_path = deploy_dir.join(".env");
    let env_map = fs::read_to_string(&env_path)
        .ok()
        .map(|s| parse_env_file(&s))
        .unwrap_or_default();
    let url = env_map
        .get("URL")
        .cloned()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            inspect_tailscale()
                .ok()
                .and_then(|t| t.cert_domains.first().map(|d| format!("https://{d}")))
        })
        .ok_or_else(|| SetupError::Config("could not determine Outline URL from .env".into()))?;

    let js = r#"
require("./build/server/storage/database");
const { sequelize } = require("./build/server/storage/database");
const { User, ApiKey } = require("./build/server/models");
const { UserRole } = require("./build/shared/types");
const { createContext } = require("./build/server/context");
(async () => {
  const user = await User.findOne({ where: { suspendedAt: null, role: UserRole.Admin }, order: [["createdAt", "ASC"]] });
  if (!user) {
    console.error("NO_OUTLINE_USER_YET");
    process.exit(2);
  }
  const key = await sequelize.transaction((transaction) =>
    ApiKey.createWithCtx(createContext({ user, transaction }), {
      name: process.env.KITE_KEY_NAME || "kite-knowledge-mcp",
      userId: user.id,
    })
  );
  console.log("__KITE_JSON__:" + JSON.stringify({ email: user.email || user.name, secret: key.value || key.secret, last4: key.last4 }));
  process.exit(0);
})().catch(err => { console.error(err); process.exit(1); });
"#;
    let name_env = format!("KITE_KEY_NAME={key_name}");
    let stdout = run_docker_compose_capture(
        deploy_dir,
        &[
            "exec", "-T", "-e", &name_env, "outline", "node", "-e", js,
        ],
    )
    .map_err(|e| {
        SetupError::Config(format!(
            "failed to mint Outline API key (complete initial browser Google login at {url} first): {e}"
        ))
    })?;

    let parsed = extract_tagged_json(&stdout)?;
    let secret = parsed
        .get("secret")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| SetupError::Config("Outline ApiKey.create returned empty secret".into()))?;
    let email = parsed
        .get("email")
        .and_then(Value::as_str)
        .unwrap_or("admin");
    let last4 = parsed
        .get("last4")
        .and_then(Value::as_str)
        .unwrap_or("****");

    let mcp_res = if auto_configure_mcp {
        Some(configure_mcp(&url, secret, None)?)
    } else {
        None
    };

    Ok(json!({
        "ok": true,
        "url": url,
        "user": email,
        "keyName": key_name,
        "last4": last4,
        "mcp": mcp_res,
    }))
}

pub fn configure_mcp(
    url: &str,
    api_key: &str,
    mcp_config_override: Option<&Path>,
) -> Result<Value> {
    let home = user_home()?;
    let outline_cfg_path = home.join(".config/kite/outline.json");
    let (resolved_url, resolved_key) = if api_key.trim().is_empty() || url.trim().is_empty() {
        let saved: OutlineMcpConfig = serde_json::from_str(&fs::read_to_string(&outline_cfg_path)?)
            .map_err(|_| {
                SetupError::Config(
                    "pass `--url` and `--api-key`, or pre-populate ~/.config/kite/outline.json"
                        .into(),
                )
            })?;
        (
            if url.trim().is_empty() {
                saved.url
            } else {
                url.trim_end_matches('/').to_string()
            },
            if api_key.trim().is_empty() {
                saved.api_key
            } else {
                api_key.trim().to_string()
            },
        )
    } else {
        (
            url.trim_end_matches('/').to_string(),
            api_key.trim().to_string(),
        )
    };

    let exe = env::current_exe()?;
    let installed_setup = home.join(".local/bin/kite-setup");
    if !installed_setup.exists() || sha256_file(&exe).ok() != sha256_file(&installed_setup).ok() {
        atomic_write(&installed_setup, &fs::read(&exe)?, 0o755)?;
    }

    let cfg = OutlineMcpConfig {
        url: resolved_url,
        api_key: resolved_key,
    };
    let cfg_bytes = format!("{}\n", serde_json::to_string_pretty(&cfg)?);
    atomic_write(&outline_cfg_path, cfg_bytes.as_bytes(), 0o600)?;

    let gemini_mcp_path = mcp_config_override
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".gemini/config/mcp_config.json"));
    let mut root_obj = if let Ok(raw) = fs::read_to_string(&gemini_mcp_path)
        && let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw)
    {
        map
    } else {
        Map::new()
    };

    let servers_val = root_obj
        .entry("mcpServers".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !servers_val.is_object() {
        *servers_val = Value::Object(Map::new());
    }
    let setup_cmd = installed_setup.to_string_lossy().into_owned();
    if let Some(servers) = servers_val.as_object_mut() {
        servers.insert(
            "knowledge".to_string(),
            json!({
                "command": setup_cmd,
                "args": ["outline", "mcp"],
            }),
        );
    }
    let out_mcp = format!(
        "{}\n",
        serde_json::to_string_pretty(&Value::Object(root_obj))?
    );
    atomic_write(&gemini_mcp_path, out_mcp.as_bytes(), 0o600)?;

    let mut codex_updated = None;
    if mcp_config_override.is_none() {
        let codex_cfg_path = home.join(".codex/config.toml");
        if codex_cfg_path.is_file()
            && let Ok(existing_toml) = fs::read_to_string(&codex_cfg_path)
        {
            let updated_toml = upsert_codex_knowledge_mcp_toml(&existing_toml, &setup_cmd);
            atomic_write(&codex_cfg_path, updated_toml.as_bytes(), 0o600)?;
            codex_updated = Some(codex_cfg_path.to_string_lossy().into_owned());
        }
    }

    Ok(json!({
        "ok": true,
        "outlineConfig": outline_cfg_path.to_string_lossy(),
        "mcpConfig": gemini_mcp_path.to_string_lossy(),
        "codexConfig": codex_updated,
        "command": setup_cmd,
    }))
}

pub(crate) fn load_outline_mcp_config(custom: Option<&Path>) -> Result<OutlineMcpConfig> {
    if let (Ok(url), Ok(api_key)) = (env::var("OUTLINE_URL"), env::var("OUTLINE_API_KEY"))
        && !url.trim().is_empty()
        && !api_key.trim().is_empty()
    {
        return Ok(OutlineMcpConfig { url, api_key });
    }
    let home = user_home()?;
    let path = custom
        .map(Path::to_path_buf)
        .unwrap_or_else(|| home.join(".config/kite/outline.json"));
    let raw = fs::read_to_string(&path).map_err(|_| {
        SetupError::Config(format!(
            "Outline MCP config not found at {}; run `kite-setup outline configure-mcp --url ... --api-key ...` first",
            path.display()
        ))
    })?;
    Ok(serde_json::from_str(&raw)?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_multiline_yaml_frontmatter_and_preserves_existing_env_secrets() {
        let sample = concat!(
            "---\n",
            "id: 00a7c1edf2e75d1e92496729a65549dc\n",
            "title: Kite 多模态 Item：共享内部渲染（2026-11-11）\n",
            "project: kite\n",
            "tags:\n",
            "- android\n",
            "- multimodal\n",
            "status: verified\n",
            "author: codex@wen.linux\n",
            "sources:\n",
            "- '2026-11-11 wen.linux owned Android 16 emulator: native-tests-final.log,\n",
            "  /home/wenshiqi/workspace/one2x/artifacts/kite/'\n",
            "- https://github.com/wenshiqi0/Kite/commit/abc\n",
            "updated_at: '2026-11-11T10:46:07+00:00'\n",
            "---\n\n",
            "## 结论\n正文内容。\n",
        );
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("00a7c1edf2e75d1e92496729a65549dc.md");
        fs::write(&file, sample).unwrap();

        let parsed = parse_knowledge_file(&file).unwrap();
        assert_eq!(parsed.id, "00a7c1edf2e75d1e92496729a65549dc");
        assert_eq!(parsed.project, "kite");
        assert!(parsed.publish);
        assert_eq!(parsed.tags, vec!["android", "multimodal"]);
        assert_eq!(parsed.sources.len(), 2);
        assert!(parsed.sources[0].contains("/home/wenshiqi/workspace/one2x/artifacts/kite/"));
        assert_eq!(
            extract_knowledge_id_marker(&parsed.formatted_markdown).as_deref(),
            Some("00a7c1edf2e75d1e92496729a65549dc")
        );

        let env1 = build_outline_env(
            None,
            "https://wen-t10.taild36e05.ts.net",
            Some("cid-1"),
            Some("csec-1"),
        )
        .unwrap();
        let map1 = parse_env_file(&env1);
        let env2 = build_outline_env(Some(&env1), "https://wen-t10.taild36e05.ts.net", None, None)
            .unwrap();
        let map2 = parse_env_file(&env2);
        assert_eq!(map1["SECRET_KEY"], map2["SECRET_KEY"]);
        assert_eq!(map1["POSTGRES_PASSWORD"], map2["POSTGRES_PASSWORD"]);
        assert_eq!(map2["GOOGLE_CLIENT_ID"], "cid-1");
        assert_eq!(map2["GOOGLE_CLIENT_SECRET"], "csec-1");

        let yaml = render_compose_yaml(3030);
        assert!(yaml.contains("\n  outline-perms:\n    image: alpine:3.20\n"));
        assert!(yaml.contains("      - \"127.0.0.1:3030:3000\"\n"));
    }
}
