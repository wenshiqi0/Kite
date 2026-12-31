//! Standalone bootstrap, live-upgrade, Tailscale/ACP configurator, and Outline
//! stack deployer for Kite Linux hosts.

pub mod deps;
pub mod host;
pub mod outline;
pub mod proactive;
pub mod push;
pub mod sunshine;
pub mod tailscale;
pub mod workspaces;

use flate2::read::{DeflateDecoder, GzDecoder};
use serde_json::Value;
use std::{
    collections::BTreeMap,
    env,
    fs::{self, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt, symlink},
    path::{Component, Path, PathBuf},
    process::{Command, Stdio},
};

#[derive(Debug, thiserror::Error)]
pub enum SetupError {
    #[error("proactive schedule: {0}")]
    Schedule(#[from] kite_proactive::Error),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("OpenSSL error: {0}")]
    Ssl(#[from] openssl::error::ErrorStack),
    #[error("configuration error: {0}")]
    Config(String),
    #[error("command `{cmd}` failed (status {code:?}): {detail}")]
    Command {
        cmd: String,
        code: Option<i32>,
        detail: String,
    },
    #[error("checksum mismatch for {label}: expected {expected}, got {actual}")]
    ChecksumMismatch {
        label: String,
        expected: String,
        actual: String,
    },
    #[error("archive error: {0}")]
    Archive(String),
    #[error("HTTP error: {0}")]
    Http(String),
}

pub type Result<T> = std::result::Result<T, SetupError>;

#[derive(Debug, Clone)]
pub struct CmdOutput {
    pub code: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

impl CmdOutput {
    pub fn stdout_str(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }

    pub fn stderr_str(&self) -> String {
        String::from_utf8_lossy(&self.stderr).into_owned()
    }
}

pub fn user_home() -> Result<PathBuf> {
    let raw = env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .ok_or_else(|| SetupError::Config("HOME is not set".into()))?;
    let path = PathBuf::from(raw);
    if !path.is_absolute() {
        return Err(SetupError::Config("HOME must be an absolute path".into()));
    }
    Ok(path)
}

pub fn expand_tilde(input: &str, home: &Path) -> PathBuf {
    if input == "~" {
        home.to_path_buf()
    } else if let Some(rest) = input.strip_prefix("~/") {
        home.join(rest)
    } else {
        PathBuf::from(input)
    }
}

pub fn current_username() -> String {
    env::var("USER")
        .or_else(|_| env::var("LOGNAME"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            run_cmd("id", &["-un"], &[], None)
                .ok()
                .map(|o| o.stdout_str().trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| "root".into())
}

pub fn is_root() -> bool {
    run_cmd("id", &["-u"], &[], None)
        .ok()
        .is_some_and(|o| o.stdout_str().trim() == "0")
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(openssl::sha::sha256(bytes))
}

pub fn sha256_file(path: &Path) -> Result<String> {
    let mut file = fs::File::open(path)?;
    let mut hasher = openssl::sha::Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finish()))
}

pub fn verify_sha256(label: &str, bytes: &[u8], expected_hex: &str) -> Result<()> {
    let actual = sha256_hex(bytes);
    let expected = expected_hex.trim().to_ascii_lowercase();
    if actual != expected {
        return Err(SetupError::ChecksumMismatch {
            label: label.to_string(),
            expected,
            actual,
        });
    }
    Ok(())
}

pub fn random_hex(byte_len: usize) -> Result<String> {
    let mut buf = vec![0u8; byte_len];
    openssl::rand::rand_bytes(&mut buf)?;
    Ok(hex::encode(buf))
}

pub fn atomic_write(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| SetupError::Config(format!("path has no parent: {}", path.display())))?;
    fs::create_dir_all(parent)?;
    let nonce = random_hex(6)?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("kite-tmp");
    let pending = parent.join(format!(
        ".{file_name}.pending-{}-{nonce}",
        std::process::id()
    ));
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(mode)
        .open(&pending)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    fs::set_permissions(&pending, fs::Permissions::from_mode(mode))?;
    if let Err(err) = fs::rename(&pending, path) {
        let _ = fs::remove_file(&pending);
        return Err(SetupError::Io(err));
    }
    Ok(())
}

pub fn atomic_symlink(link_path: &Path, target: &Path) -> Result<()> {
    let parent = link_path.parent().ok_or_else(|| {
        SetupError::Config(format!("invalid symlink path: {}", link_path.display()))
    })?;
    fs::create_dir_all(parent)?;
    let nonce = random_hex(6)?;
    let pending = parent.join(format!(".kite-link-{}-{nonce}", std::process::id()));
    symlink(target, &pending)?;
    if let Err(err) = fs::rename(&pending, link_path) {
        let _ = fs::remove_file(&pending);
        return Err(SetupError::Io(err));
    }
    Ok(())
}

pub fn find_in_path(binary: &str, extra_dirs: &[PathBuf]) -> Option<PathBuf> {
    let mut dirs: Vec<PathBuf> = extra_dirs.to_vec();
    if let Some(path_var) = env::var_os("PATH") {
        dirs.extend(env::split_paths(&path_var));
    }
    dirs.extend([
        PathBuf::from("/usr/local/bin"),
        PathBuf::from("/usr/bin"),
        PathBuf::from("/bin"),
        PathBuf::from("/usr/sbin"),
        PathBuf::from("/sbin"),
    ]);
    for dir in dirs {
        let candidate = dir.join(binary);
        if fs::metadata(&candidate)
            .is_ok_and(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        {
            return Some(candidate);
        }
    }
    None
}

pub fn run_cmd(
    program: &str,
    args: &[&str],
    env_overrides: &[(&str, &str)],
    stdin_bytes: Option<&[u8]>,
) -> Result<CmdOutput> {
    let mut cmd = Command::new(program);
    cmd.args(args).stdout(Stdio::piped()).stderr(Stdio::piped());
    if stdin_bytes.is_some() {
        cmd.stdin(Stdio::piped());
    } else {
        cmd.stdin(Stdio::null());
    }
    for (k, v) in env_overrides {
        cmd.env(k, v);
    }
    let mut child = cmd.spawn().map_err(|err| SetupError::Command {
        cmd: format!("{program} {}", args.join(" ")),
        code: None,
        detail: err.to_string(),
    })?;
    if let Some(input) = stdin_bytes
        && let Some(mut stdin) = child.stdin.take()
    {
        stdin.write_all(input)?;
    }
    let output = child.wait_with_output()?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
        let detail = if !stderr.is_empty() {
            stderr
        } else if !stdout.is_empty() {
            stdout
        } else {
            "command exited with non-zero status".into()
        };
        return Err(SetupError::Command {
            cmd: format!("{program} {}", args.join(" ")),
            code: output.status.code(),
            detail,
        });
    }
    Ok(CmdOutput {
        code: output.status.code(),
        stdout: output.stdout,
        stderr: output.stderr,
    })
}

pub fn run_cmd_streaming(
    program: &str,
    args: &[&str],
    env_overrides: &[(&str, &str)],
    cwd: Option<&Path>,
) -> Result<()> {
    let mut cmd = Command::new(program);
    cmd.args(args)
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());
    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    for (k, v) in env_overrides {
        cmd.env(k, v);
    }
    let status = cmd.status().map_err(|err| SetupError::Command {
        cmd: format!("{program} {}", args.join(" ")),
        code: None,
        detail: err.to_string(),
    })?;
    if !status.success() {
        return Err(SetupError::Command {
            cmd: format!("{program} {}", args.join(" ")),
            code: status.code(),
            detail: "streaming command exited with non-zero status".into(),
        });
    }
    Ok(())
}

struct PrivateCurlConfig {
    path: PathBuf,
}

impl PrivateCurlConfig {
    fn new(headers: &[String]) -> Result<Self> {
        let base = env::temp_dir();
        let nonce = random_hex(8)?;
        let path = base.join(format!(".kite-curl-{}-{nonce}.cfg", std::process::id()));
        let mut body = String::new();
        for h in headers {
            let escaped = h.replace('\\', "\\\\").replace('"', "\\\"");
            body.push_str(&format!("header = \"{escaped}\"\n"));
        }
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&path)?;
        file.write_all(body.as_bytes())?;
        file.sync_all()?;
        Ok(Self { path })
    }
}

impl Drop for PrivateCurlConfig {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

fn is_tailnet_or_local_url(url: &str) -> bool {
    let after_scheme = url.split_once("://").map(|(_, rest)| rest).unwrap_or(url);
    let host_port = after_scheme.split('/').next().unwrap_or("");
    let host = host_port.split(':').next().unwrap_or("");
    host.ends_with(".ts.net")
        || matches!(host, "127.0.0.1" | "localhost")
        || host.starts_with("100.")
}

pub fn http_get_bytes(url: &str, bearer_token: Option<&str>) -> Result<Vec<u8>> {
    let mut headers = vec!["User-Agent: kite-setup/1.0".to_string()];
    if let Some(token) = bearer_token.filter(|t| !t.trim().is_empty()) {
        headers.push(format!("Authorization: Bearer {}", token.trim()));
    }
    let cfg = PrivateCurlConfig::new(&headers)?;
    let cfg_arg = cfg.path.to_string_lossy().into_owned();
    let mut args = vec![
        "-fsSL",
        "--retry",
        "3",
        "--connect-timeout",
        "15",
        "--max-time",
        "300",
    ];
    if is_tailnet_or_local_url(url) {
        args.extend(["--noproxy", "*"]);
    }
    args.extend(["-K", &cfg_arg, url]);
    let out = run_cmd("curl", &args, &[], None)
        .map_err(|e| SetupError::Http(format!("GET {url}: {e}")))?;
    Ok(out.stdout)
}

pub fn http_post_json(url: &str, bearer_token: &str, payload: &Value) -> Result<Value> {
    let headers = vec![
        "User-Agent: kite-setup/1.0".to_string(),
        "Content-Type: application/json".to_string(),
        "Accept: application/json".to_string(),
        format!("Authorization: Bearer {}", bearer_token.trim()),
    ];
    let cfg = PrivateCurlConfig::new(&headers)?;
    let cfg_arg = cfg.path.to_string_lossy().into_owned();
    let req_bytes = serde_json::to_vec(payload)?;
    let bypass_proxy = is_tailnet_or_local_url(url);

    for attempt in 0..6u64 {
        let mut args = vec![
            "-sS",
            "--connect-timeout",
            "10",
            "--max-time",
            "45",
            "-X",
            "POST",
        ];
        if bypass_proxy {
            args.extend(["--noproxy", "*"]);
        }
        args.extend([
            "-K",
            &cfg_arg,
            "--data-binary",
            "@-",
            "-w",
            "\n%{http_code}",
            url,
        ]);
        let out = run_cmd("curl", &args, &[], Some(&req_bytes))
            .map_err(|e| SetupError::Http(format!("POST {url}: {e}")))?;
        let raw = out.stdout_str();
        let (body_part, status_part) = raw
            .rsplit_once('\n')
            .ok_or_else(|| SetupError::Http(format!("malformed curl response from {url}")))?;
        let status: u16 = status_part.trim().parse().map_err(|_| {
            SetupError::Http(format!("invalid HTTP status `{status_part}` from {url}"))
        })?;
        if status == 429 && attempt < 5 {
            std::thread::sleep(std::time::Duration::from_secs(2 * (attempt + 1)));
            continue;
        }
        if !(200..300).contains(&status) {
            let preview: String = body_part.chars().take(400).collect();
            return Err(SetupError::Http(format!(
                "POST {url} returned HTTP {status}: {preview}"
            )));
        }
        return serde_json::from_str::<Value>(body_part)
            .map_err(|e| SetupError::Http(format!("invalid JSON from {url}: {e}")));
    }
    Err(SetupError::Http(format!(
        "POST {url} exhausted rate-limit retries"
    )))
}

pub fn parse_sha256sums(contents: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for line in contents.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let Some(hash) = parts.next() else {
            continue;
        };
        let Some(rest) = parts.next() else {
            continue;
        };
        let name = rest.trim().trim_start_matches('*');
        if hash.len() == 64 && hash.chars().all(|c| c.is_ascii_hexdigit()) && !name.is_empty() {
            map.insert(name.to_string(), hash.to_ascii_lowercase());
        }
    }
    map
}

fn sanitize_relative_path(raw: &str, strip_first: bool) -> Result<Option<PathBuf>> {
    let trimmed = raw.trim_matches('\0').trim_end_matches('/');
    if trimmed.is_empty() {
        return Ok(None);
    }
    let path = Path::new(trimmed);
    if path.is_absolute() {
        return Err(SetupError::Archive(format!(
            "archive entry has absolute path: {trimmed}"
        )));
    }
    let mut components = Vec::new();
    for comp in path.components() {
        match comp {
            Component::Normal(seg) => components.push(seg),
            Component::CurDir => {}
            _ => {
                return Err(SetupError::Archive(format!(
                    "unsafe path component in archive entry: {trimmed}"
                )));
            }
        }
    }
    let slice = if strip_first {
        if components.len() <= 1 {
            return Ok(None);
        }
        &components[1..]
    } else {
        &components[..]
    };
    let mut clean = PathBuf::new();
    for seg in slice {
        clean.push(seg);
    }
    Ok(Some(clean))
}

/// Extracts a `.tar.gz` archive (USTAR / POSIX tar) in pure Rust without requiring external `tar`.
pub fn extract_tar_gz(tar_gz_bytes: &[u8], dest_dir: &Path, strip_first: bool) -> Result<()> {
    fs::create_dir_all(dest_dir)?;
    let mut gz = GzDecoder::new(tar_gz_bytes);
    let mut tar_bytes = Vec::new();
    gz.read_to_end(&mut tar_bytes)?;

    let mut offset = 0usize;
    let mut pax_path: Option<String> = None;
    while offset + 512 <= tar_bytes.len() {
        let header = &tar_bytes[offset..offset + 512];
        offset += 512;
        if header.iter().all(|&b| b == 0) {
            break;
        }
        let name_field = std::str::from_utf8(&header[0..100])
            .map_err(|_| SetupError::Archive("non-UTF8 tar entry name".into()))?
            .trim_end_matches('\0');
        let prefix_field = std::str::from_utf8(&header[345..500])
            .unwrap_or("")
            .trim_end_matches('\0');
        let raw_name = if let Some(pax) = pax_path.take() {
            pax
        } else if !prefix_field.is_empty() {
            format!("{prefix_field}/{name_field}")
        } else {
            name_field.to_string()
        };

        let mode_str = std::str::from_utf8(&header[100..108])
            .unwrap_or("0000644")
            .trim_matches(|c: char| c == '\0' || c.is_ascii_whitespace());
        let mode = u32::from_str_radix(mode_str, 8).unwrap_or(0o644) & 0o777;

        let size_str = std::str::from_utf8(&header[124..136])
            .map_err(|_| SetupError::Archive("invalid tar size field".into()))?
            .trim_matches(|c: char| c == '\0' || c.is_ascii_whitespace());
        let size = if size_str.is_empty() {
            0usize
        } else {
            usize::from_str_radix(size_str, 8)
                .map_err(|_| SetupError::Archive(format!("invalid octal size: {size_str}")))?
        };
        if offset + size > tar_bytes.len() {
            return Err(SetupError::Archive("truncated tar entry payload".into()));
        }
        let payload = &tar_bytes[offset..offset + size];
        let padded = (size + 511) & !511;
        offset = offset.saturating_add(padded);

        let typeflag = header[156];
        match typeflag {
            b'x' => {
                // PAX extended header: parse optional `path=` record
                if let Ok(text) = std::str::from_utf8(payload) {
                    for line in text.lines() {
                        if let Some((_, kv)) = line.split_once(' ')
                            && let Some(val) = kv.strip_prefix("path=")
                        {
                            pax_path = Some(val.to_string());
                        }
                    }
                }
            }
            b'L' => {
                // GNU LongLink
                if let Ok(text) = std::str::from_utf8(payload) {
                    pax_path = Some(text.trim_end_matches('\0').to_string());
                }
            }
            b'5' => {
                if let Some(rel) = sanitize_relative_path(&raw_name, strip_first)? {
                    fs::create_dir_all(dest_dir.join(rel))?;
                }
            }
            0 | b'0' => {
                if let Some(rel) = sanitize_relative_path(&raw_name, strip_first)? {
                    let target = dest_dir.join(rel);
                    let perm = if mode & 0o111 != 0 { 0o755 } else { 0o644 };
                    atomic_write(&target, payload, perm)?;
                }
            }
            b'g' => {}
            other => {
                return Err(SetupError::Archive(format!(
                    "unsupported tar entry type '{}' for {raw_name}",
                    other as char
                )));
            }
        }
    }
    Ok(())
}

/// Extracts a single file matching `entry_suffix` from a standard ZIP archive using End-of-Central-Directory
/// metadata (handles data-descriptor streaming ZIPs like GitHub's `bun-linux-x64.zip` without `unzip`).
pub fn extract_zip_single_file(zip_bytes: &[u8], entry_suffix: &str) -> Result<Vec<u8>> {
    if zip_bytes.len() < 22 {
        return Err(SetupError::Archive("ZIP archive is too small".into()));
    }
    let min_search = zip_bytes.len().saturating_sub(65_557);
    let mut eocd_pos = None;
    for i in (min_search..=zip_bytes.len() - 22).rev() {
        if &zip_bytes[i..i + 4] == b"PK\x05\x06" {
            eocd_pos = Some(i);
            break;
        }
    }
    let eocd =
        eocd_pos.ok_or_else(|| SetupError::Archive("ZIP EOCD signature not found".into()))?;
    let total_entries = u16::from_le_bytes([zip_bytes[eocd + 10], zip_bytes[eocd + 11]]) as usize;
    let cd_offset = u32::from_le_bytes([
        zip_bytes[eocd + 16],
        zip_bytes[eocd + 17],
        zip_bytes[eocd + 18],
        zip_bytes[eocd + 19],
    ]) as usize;

    let mut pos = cd_offset;
    for _ in 0..total_entries {
        if pos + 46 > zip_bytes.len() || &zip_bytes[pos..pos + 4] != b"PK\x01\x02" {
            return Err(SetupError::Archive("corrupt ZIP central directory".into()));
        }
        let method = u16::from_le_bytes([zip_bytes[pos + 10], zip_bytes[pos + 11]]);
        let comp_size = u32::from_le_bytes([
            zip_bytes[pos + 20],
            zip_bytes[pos + 21],
            zip_bytes[pos + 22],
            zip_bytes[pos + 23],
        ]) as usize;
        let uncomp_size = u32::from_le_bytes([
            zip_bytes[pos + 24],
            zip_bytes[pos + 25],
            zip_bytes[pos + 26],
            zip_bytes[pos + 27],
        ]) as usize;
        let name_len = u16::from_le_bytes([zip_bytes[pos + 28], zip_bytes[pos + 29]]) as usize;
        let extra_len = u16::from_le_bytes([zip_bytes[pos + 30], zip_bytes[pos + 31]]) as usize;
        let comment_len = u16::from_le_bytes([zip_bytes[pos + 32], zip_bytes[pos + 33]]) as usize;
        let local_offset = u32::from_le_bytes([
            zip_bytes[pos + 42],
            zip_bytes[pos + 43],
            zip_bytes[pos + 44],
            zip_bytes[pos + 45],
        ]) as usize;
        if pos + 46 + name_len > zip_bytes.len() {
            return Err(SetupError::Archive("truncated ZIP entry name".into()));
        }
        let name = std::str::from_utf8(&zip_bytes[pos + 46..pos + 46 + name_len]).unwrap_or("");
        pos += 46 + name_len + extra_len + comment_len;

        if name == entry_suffix || name.ends_with(entry_suffix) {
            if local_offset + 30 > zip_bytes.len()
                || &zip_bytes[local_offset..local_offset + 4] != b"PK\x03\x04"
            {
                return Err(SetupError::Archive("invalid ZIP local file header".into()));
            }
            let l_name =
                u16::from_le_bytes([zip_bytes[local_offset + 26], zip_bytes[local_offset + 27]])
                    as usize;
            let l_extra =
                u16::from_le_bytes([zip_bytes[local_offset + 28], zip_bytes[local_offset + 29]])
                    as usize;
            let data_start = local_offset + 30 + l_name + l_extra;
            let data_end = data_start.saturating_add(comp_size);
            if data_end > zip_bytes.len() {
                return Err(SetupError::Archive("truncated ZIP compressed data".into()));
            }
            let raw_slice = &zip_bytes[data_start..data_end];
            let out = match method {
                0 => raw_slice.to_vec(),
                8 => {
                    let mut decoder = DeflateDecoder::new(raw_slice);
                    let mut out = Vec::with_capacity(uncomp_size);
                    decoder.read_to_end(&mut out)?;
                    out
                }
                other => {
                    return Err(SetupError::Archive(format!(
                        "unsupported ZIP compression method {other} for {name}"
                    )));
                }
            };
            if out.len() != uncomp_size {
                return Err(SetupError::Archive(format!(
                    "ZIP uncompressed size mismatch for {name}: expected {uncomp_size}, got {}",
                    out.len()
                )));
            }
            return Ok(out);
        }
    }
    Err(SetupError::Archive(format!(
        "ZIP entry matching `{entry_suffix}` not found"
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{Compression, write::DeflateEncoder, write::GzEncoder};

    #[test]
    fn parses_sha256sums_lines() {
        let h1 = "b3817fb6ca2315324e69bda25cb1daf541733a6418dbe3de15ad37757c4e4e0c";
        let h2 = "fca9dc01fa845aa47db27a36648eda6b831819e3ef97c96d81479707e6e918f7";
        let text = format!("{h1}  kite.apk\n{h2} *kite-host.tar.gz\n");
        let parsed = parse_sha256sums(&text);
        assert_eq!(parsed.get("kite.apk").map(String::as_str), Some(h1));
        assert_eq!(parsed.get("kite-host.tar.gz").map(String::as_str), Some(h2));
    }

    #[test]
    fn extracts_ustar_tar_gz_and_rejects_traversal() {
        fn make_tar_entry(name: &str, mode: u32, body: &[u8]) -> Vec<u8> {
            let mut header = [0u8; 512];
            header[..name.len()].copy_from_slice(name.as_bytes());
            let mode_s = format!("{mode:07o}\0");
            header[100..108].copy_from_slice(mode_s.as_bytes());
            header[108..116].copy_from_slice(b"0000000\0");
            header[116..124].copy_from_slice(b"0000000\0");
            let size_s = format!("{:011o}\0", body.len());
            header[124..136].copy_from_slice(size_s.as_bytes());
            header[136..148].copy_from_slice(b"00000000000\0");
            header[148..156].fill(b' ');
            header[156] = b'0';
            header[257..263].copy_from_slice(b"ustar\0");
            header[263..265].copy_from_slice(b"00");
            let sum: u32 = header.iter().map(|&b| u32::from(b)).sum();
            let sum_s = format!("{sum:06o}\0 ");
            header[148..156].copy_from_slice(sum_s.as_bytes());

            let mut out = header.to_vec();
            out.extend_from_slice(body);
            let pad = (512 - (body.len() % 512)) % 512;
            out.extend(std::iter::repeat_n(0u8, pad));
            out
        }

        let mut tar = make_tar_entry("kite-host-0.2.21/kite-node", 0o755, b"#!/bin/sh\necho ok\n");
        tar.extend_from_slice(&make_tar_entry(
            "kite-host-0.2.21/skills/kite/SKILL.md",
            0o644,
            b"# Skill\n",
        ));
        tar.extend(std::iter::repeat_n(0u8, 1024));

        let mut gz = GzEncoder::new(Vec::new(), Compression::default());
        gz.write_all(&tar).unwrap();
        let compressed = gz.finish().unwrap();

        let dir = tempfile::tempdir().unwrap();
        extract_tar_gz(&compressed, dir.path(), true).unwrap();
        assert_eq!(
            fs::read(dir.path().join("kite-node")).unwrap(),
            b"#!/bin/sh\necho ok\n"
        );
        assert_eq!(
            fs::read(dir.path().join("skills/kite/SKILL.md")).unwrap(),
            b"# Skill\n"
        );

        // Traversal attempt must fail
        let mut bad_tar = make_tar_entry("kite-host/../escape.txt", 0o644, b"nope");
        bad_tar.extend(std::iter::repeat_n(0u8, 1024));
        let mut bad_gz = GzEncoder::new(Vec::new(), Compression::default());
        bad_gz.write_all(&bad_tar).unwrap();
        assert!(extract_tar_gz(&bad_gz.finish().unwrap(), dir.path(), true).is_err());
    }

    #[test]
    fn extracts_deflate_entry_from_zip() {
        let payload = b"hello bun binary payload 1234567890";
        let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
        enc.write_all(payload).unwrap();
        let compressed = enc.finish().unwrap();

        let name = b"bun-linux-x64/bun";
        let mut zip = Vec::new();
        // Local file header
        zip.extend_from_slice(b"PK\x03\x04");
        zip.extend_from_slice(&20u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&8u16.to_le_bytes()); // deflate
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u32.to_le_bytes());
        zip.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
        zip.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        zip.extend_from_slice(&(name.len() as u16).to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(name);
        zip.extend_from_slice(&compressed);

        let cd_offset = zip.len() as u32;
        // Central directory header
        zip.extend_from_slice(b"PK\x01\x02");
        zip.extend_from_slice(&20u16.to_le_bytes());
        zip.extend_from_slice(&20u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&8u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u32.to_le_bytes());
        zip.extend_from_slice(&(compressed.len() as u32).to_le_bytes());
        zip.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        zip.extend_from_slice(&(name.len() as u16).to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u32.to_le_bytes());
        zip.extend_from_slice(&0u32.to_le_bytes()); // local_offset = 0
        zip.extend_from_slice(name);
        let cd_size = (zip.len() as u32) - cd_offset;

        // EOCD
        zip.extend_from_slice(b"PK\x05\x06");
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());
        zip.extend_from_slice(&1u16.to_le_bytes());
        zip.extend_from_slice(&1u16.to_le_bytes());
        zip.extend_from_slice(&cd_size.to_le_bytes());
        zip.extend_from_slice(&cd_offset.to_le_bytes());
        zip.extend_from_slice(&0u16.to_le_bytes());

        let extracted = extract_zip_single_file(&zip, "/bun").unwrap();
        assert_eq!(extracted, payload);
    }
}
