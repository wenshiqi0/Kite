//! Sunshine remote-desktop host lifecycle for Kite Linux hosts:
//! - User-space SHA-256-verified Sunshine installation (AppImage extraction, zero root/FUSE needed)
//! - Base systemd user units (`herdr.service` and `app-dev.lizardbyte.app.Sunshine.service`)
//! - Active X11 display/session & GPU encoder (`vaapi` vs `software`) auto-detection
//! - Initial `sunshine.conf` & `apps.json` seeding + `node.json` desktop/Sunshine reconciliation
//! - Zero-browser automatic Moonlight/Kite PIN pairing (`sunshine --creds` + `0600` `admin-credentials.json`)
//! - Privileged `root-bootstrap` for `/dev/uinput` + `/dev/uhid` udev rules, `input`/`render`/`video` groups, and optional `.deb` install

use crate::{
    Result, SetupError, atomic_symlink, atomic_write, find_in_path, http_get_bytes, is_root,
    random_hex, run_cmd, run_cmd_streaming, tailscale::run_privileged, user_home, verify_sha256,
};
use serde::Serialize;
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    env,
    fs::{self, OpenOptions},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

pub const PINNED_SUNSHINE_VERSION: &str = "2026.914.233613";
pub const PINNED_SUNSHINE_X64_APPIMAGE_SHA256: &str =
    "6f80297a853bcf8cda114ff131b5c0a8c9a4d96a2a9c3dee1f04c39c54206846";
pub const PINNED_SUNSHINE_ARM64_APPIMAGE_SHA256: &str =
    "d352134d9e6161ac1e3d7d1699fb0e5eff0a3460eee4d5cc131d52b04cb91152";

pub const PINNED_DEB_UBUNTU2404_AMD64_SHA256: &str =
    "c38e9c705f650f8705f61702717e99bec34044c5028fcb8f23a08fe041292c21";
pub const PINNED_DEB_UBUNTU2204_AMD64_SHA256: &str =
    "c7645396027b0601a09d49de89674b80b3c9ac7a3dffe0d52703738dab072f1c";
pub const PINNED_DEB_DEBIAN_TRIXIE_AMD64_SHA256: &str =
    "a86f858cbae57f60ecebd445402ee0295c1c057b857bd45d44c2ea2d255cbbfb";

pub const SUNSHINE_UNIT_NAME: &str = "app-dev.lizardbyte.app.Sunshine.service";
pub const HERDR_UNIT_NAME: &str = "herdr.service";
pub const DEFAULT_SUNSHINE_PORT: u16 = 47989;

const ROOT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

const SUNSHINE_UDEV_RULES: &str = "\
# Managed by kite-setup: native virtual input & gamepad access for Sunshine
KERNEL==\"uinput\", SUBSYSTEM==\"misc\", OPTIONS+=\"static_node=uinput\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
KERNEL==\"uhid\", OPTIONS+=\"static_node=uhid\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
SUBSYSTEM==\"hidraw\", KERNEL==\"hidraw*\", IMPORT{parent}=\"HID_*\"
SUBSYSTEM==\"hidraw\", KERNEL==\"hidraw*\", ENV{HID_PHYS}==\"libvirtualhid/uhid/*\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
SUBSYSTEM==\"input\", KERNEL==\"event*\", ATTRS{phys}==\"libvirtualhid/uhid/*\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
SUBSYSTEM==\"hidraw\", KERNEL==\"hidraw*\", ENV{HID_NAME}==\"Sunshine (libvirtualhid)*\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
SUBSYSTEMS==\"input\", ATTRS{name}==\"Sunshine (libvirtualhid)*\", GROUP=\"input\", MODE=\"0660\", TAG+=\"uaccess\"
";

const SUNSHINE_MODULES_CONF: &str = "\
# Managed by kite-setup: virtual input & gamepad kernel modules for Sunshine
uinput
uhid
";

#[derive(Debug, Clone, Default)]
pub struct SunshineSetupOptions {
    pub force_install: bool,
    pub setup_input_rules: bool,
    pub port: u16,
}

#[derive(Debug, Clone, Serialize)]
pub struct SunshineReport {
    pub binary_path: String,
    pub binary_installed: bool,
    pub unit_path: String,
    pub config_seeded: bool,
    pub credentials_seeded: bool,
    pub auto_pin_ready: bool,
    pub uinput_accessible: bool,
    pub uhid_accessible: bool,
    pub render_accessible: bool,
    pub detected_display: Option<String>,
    pub encoder: String,
    pub available: bool,
    pub port: u16,
    pub state: Option<String>,
}

fn current_uid_string() -> String {
    run_cmd("id", &["-u"], &[], None)
        .ok()
        .map(|o| o.stdout_str().trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "1000".into())
}

pub fn device_rw_accessible(path: &Path) -> bool {
    OpenOptions::new().read(true).write(true).open(path).is_ok()
}

pub fn uinput_ready() -> bool {
    device_rw_accessible(Path::new("/dev/uinput"))
}

fn systemd_unit_exists(home: &Path, unit_name: &str) -> Option<PathBuf> {
    let candidates = [
        home.join(".config/systemd/user").join(unit_name),
        PathBuf::from("/etc/systemd/user").join(unit_name),
        PathBuf::from("/usr/lib/systemd/user").join(unit_name),
        PathBuf::from("/lib/systemd/user").join(unit_name),
    ];
    candidates.into_iter().find(|p| p.exists())
}

fn appimage_root_for_binary(binary: &Path) -> Option<PathBuf> {
    let resolved = fs::canonicalize(binary).unwrap_or_else(|_| binary.to_path_buf());
    // Matches `<appdir>/usr/bin/sunshine` where `<appdir>/usr/share/sunshine` exists
    let usr_dir = resolved.parent()?.parent()?;
    if usr_dir.file_name().and_then(|s| s.to_str()) != Some("usr") {
        return None;
    }
    let appdir = usr_dir.parent()?;
    if appdir.join("usr/share/sunshine").is_dir() && appdir != Path::new("/") {
        Some(appdir.to_path_buf())
    } else {
        None
    }
}

pub fn render_herdr_unit(herdr_bin: &Path) -> String {
    format!(
        "[Unit]\n\
Description=Persistent Herdr agent runtime\n\
\n\
[Service]\n\
Type=simple\n\
ExecStart={} server\n\
Restart=on-failure\n\
RestartSec=2\n\
KillMode=process\n\
\n\
[Install]\n\
WantedBy=default.target\n",
        herdr_bin.display()
    )
}

pub fn render_sunshine_unit(sunshine_bin: &Path, working_dir: Option<&Path>) -> String {
    let workdir_line = working_dir
        .map(|d| format!("WorkingDirectory={}\n", d.display()))
        .unwrap_or_default();
    format!(
        "[Unit]\n\
Description=Self-hosted desktop stream host for Kite (Sunshine)\n\
StartLimitIntervalSec=300\n\
StartLimitBurst=5\n\
\n\
[Service]\n\
Type=simple\n\
{workdir_line}ExecStart={}\n\
Restart=on-failure\n\
RestartSec=5s\n\
TimeoutStopSec=20s\n\
\n\
[Install]\n\
WantedBy=default.target\n\
Alias=sunshine.service\n",
        sunshine_bin.display()
    )
}

pub fn ensure_sunshine_binary(home: &Path, force_install: bool) -> Result<(PathBuf, bool)> {
    let candidates = [home.join(".local/bin")];
    if !force_install && let Some(existing) = find_in_path("sunshine", &candidates) {
        return Ok((existing, false));
    }

    let (asset_name, expected_sha256) = match env::consts::ARCH {
        "x86_64" => (
            format!("Sunshine_{PINNED_SUNSHINE_VERSION}_x86_64.AppImage"),
            PINNED_SUNSHINE_X64_APPIMAGE_SHA256,
        ),
        "aarch64" => (
            format!("Sunshine_{PINNED_SUNSHINE_VERSION}_aarch64.AppImage"),
            PINNED_SUNSHINE_ARM64_APPIMAGE_SHA256,
        ),
        other => {
            return Err(SetupError::Config(format!(
                "automatic Sunshine bootstrap supports x86_64/aarch64 Linux (got {other})"
            )));
        }
    };

    let url = format!(
        "https://github.com/SunshineStream/Sunshine/releases/download/v{PINNED_SUNSHINE_VERSION}/{asset_name}"
    );
    eprintln!("==> Downloading Sunshine v{PINNED_SUNSHINE_VERSION} ({url})...");
    let bytes = http_get_bytes(&url, None)?;
    verify_sha256(&asset_name, &bytes, expected_sha256)?;

    let staging = env::temp_dir().join(format!(
        "kite-sunshine-extract-{}-{}",
        std::process::id(),
        random_hex(6)?
    ));
    fs::create_dir_all(&staging)?;
    let extract_res = (|| -> Result<PathBuf> {
        let appimage_path = staging.join(&asset_name);
        atomic_write(&appimage_path, &bytes, 0o755)?;
        eprintln!("==> Extracting Sunshine AppImage into user-space runtime...");
        let mut cmd = std::process::Command::new(&appimage_path);
        cmd.arg("--appimage-extract")
            .current_dir(&staging)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped());
        let out = cmd.output()?;
        if !out.status.success() {
            return Err(SetupError::Command {
                cmd: format!("{} --appimage-extract", appimage_path.display()),
                code: out.status.code(),
                detail: String::from_utf8_lossy(&out.stderr).trim().to_string(),
            });
        }
        let extracted = staging.join("squashfs-root");
        let bin_inside = extracted.join("usr/bin/sunshine");
        if !bin_inside.is_file() {
            return Err(SetupError::Archive(
                "extracted Sunshine AppImage did not contain usr/bin/sunshine".into(),
            ));
        }

        let install_base = home.join(".local/lib/sunshine");
        fs::create_dir_all(&install_base)?;
        let final_dir = install_base.join(PINNED_SUNSHINE_VERSION);
        let backup_dir =
            install_base.join(format!(".{PINNED_SUNSHINE_VERSION}.old-{}", random_hex(4)?));
        if final_dir.exists() {
            fs::rename(&final_dir, &backup_dir)?;
        }
        if let Err(err) = copy_or_move_dir(&extracted, &final_dir) {
            if backup_dir.exists() {
                let _ = fs::rename(&backup_dir, &final_dir);
            }
            return Err(err);
        }
        if backup_dir.exists() {
            let _ = fs::remove_dir_all(&backup_dir);
        }

        let target_bin = final_dir.join("usr/bin/sunshine");
        let link_path = home.join(".local/bin/sunshine");
        atomic_symlink(&link_path, &target_bin)?;
        Ok(link_path)
    })();
    let _ = fs::remove_dir_all(&staging);
    Ok((extract_res?, true))
}

fn copy_or_move_dir(src: &Path, dst: &Path) -> Result<()> {
    if fs::rename(src, dst).is_ok() {
        return Ok(());
    }
    // Cross-filesystem fallback (`/tmp` tmpfs -> `$HOME` ext4/btrfs)
    run_cmd(
        "cp",
        &["-a", &src.to_string_lossy(), &dst.to_string_lossy()],
        &[],
        None,
    )?;
    Ok(())
}

pub fn ensure_base_user_units(
    home: &Path,
    herdr_bin: &Path,
    sunshine_bin: &Path,
) -> Result<(PathBuf, PathBuf, bool)> {
    let mut created_any = false;
    let user_herdr = home.join(".config/systemd/user").join(HERDR_UNIT_NAME);
    let herdr_unit = if user_herdr.exists()
        || matches!(
            herdr_bin.file_name().and_then(|s| s.to_str()),
            Some("hc" | "herdr-core" | "none")
        ) {
        user_herdr
    } else if !herdr_bin.starts_with(home)
        && let Some(existing) = systemd_unit_exists(home, HERDR_UNIT_NAME)
    {
        existing
    } else {
        atomic_write(&user_herdr, render_herdr_unit(herdr_bin).as_bytes(), 0o644)?;
        created_any = true;
        user_herdr
    };

    let user_sunshine = home.join(".config/systemd/user").join(SUNSHINE_UNIT_NAME);
    let sunshine_unit = if user_sunshine.exists() {
        user_sunshine
    } else if !sunshine_bin.starts_with(home)
        && let Some(existing) = systemd_unit_exists(home, SUNSHINE_UNIT_NAME)
    {
        existing
    } else {
        let workdir = appimage_root_for_binary(sunshine_bin);
        atomic_write(
            &user_sunshine,
            render_sunshine_unit(sunshine_bin, workdir.as_deref()).as_bytes(),
            0o644,
        )?;
        created_any = true;
        user_sunshine
    };

    Ok((herdr_unit, sunshine_unit, created_any))
}

pub fn detect_x11_environment(home: &Path) -> BTreeMap<String, String> {
    let mut env_map = BTreeMap::new();
    let uid = current_uid_string();
    let default_runtime = format!("/run/user/{uid}");
    let runtime_dir = env::var("XDG_RUNTIME_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or(default_runtime);
    env_map.insert("XDG_RUNTIME_DIR".into(), runtime_dir.clone());

    let bus_path = format!("{runtime_dir}/bus");
    if let Ok(bus) = env::var("DBUS_SESSION_BUS_ADDRESS")
        && !bus.is_empty()
    {
        env_map.insert("DBUS_SESSION_BUS_ADDRESS".into(), bus);
    } else if Path::new(&bus_path).exists() {
        env_map.insert(
            "DBUS_SESSION_BUS_ADDRESS".into(),
            format!("unix:path={bus_path}"),
        );
    }

    for key in [
        "DISPLAY",
        "XAUTHORITY",
        "XDG_SESSION_TYPE",
        "XDG_CURRENT_DESKTOP",
    ] {
        if let Ok(val) = env::var(key)
            && !val.trim().is_empty()
        {
            env_map.insert(key.into(), val);
        }
    }

    if !env_map.contains_key("DISPLAY")
        && let Ok(entries) = fs::read_dir("/proc")
    {
        let session_comms = [
            "xfce4-session",
            "xfwm4",
            "gnome-shell",
            "plasmashell",
            "cinnamon",
            "mate-session",
            "openbox",
            "i3",
            "lxqt-session",
        ];
        let home_str = home.to_string_lossy();
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(pid_str) = name.to_str() else {
                continue;
            };
            if !pid_str.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let comm_path = entry.path().join("comm");
            let Ok(comm) = fs::read_to_string(&comm_path) else {
                continue;
            };
            if !session_comms.contains(&comm.trim()) {
                continue;
            }
            let Ok(raw_env) = fs::read(entry.path().join("environ")) else {
                continue;
            };
            let kv: BTreeMap<String, String> = raw_env
                .split(|&b| b == 0)
                .filter_map(|item| {
                    let text = std::str::from_utf8(item).ok()?;
                    let (k, v) = text.split_once('=')?;
                    Some((k.to_string(), v.to_string()))
                })
                .collect();
            if kv.get("HOME").map(String::as_str) != Some(home_str.as_ref()) {
                continue;
            }
            if let Some(disp) = kv.get("DISPLAY").filter(|s| !s.is_empty()) {
                env_map.insert("DISPLAY".into(), disp.clone());
                for k in [
                    "XAUTHORITY",
                    "DBUS_SESSION_BUS_ADDRESS",
                    "XDG_SESSION_TYPE",
                    "XDG_CURRENT_DESKTOP",
                ] {
                    if let Some(v) = kv.get(k).filter(|s| !s.is_empty()) {
                        env_map.entry(k.into()).or_insert_with(|| v.clone());
                    }
                }
                break;
            }
        }
    }

    // Fallback check for X11 sockets in `/tmp/.X11-unix/X*` when `xdpyinfo` or `xset` is available
    if !env_map.contains_key("DISPLAY")
        && let Ok(socks) = fs::read_dir("/tmp/.X11-unix")
    {
        let mut displays: Vec<u32> = socks
            .flatten()
            .filter_map(|e| {
                e.file_name()
                    .to_str()?
                    .strip_prefix('X')?
                    .parse::<u32>()
                    .ok()
            })
            .collect();
        displays.sort_unstable();
        for num in displays {
            let candidate = format!(":{num}");
            let xauth = home.join(".Xauthority");
            let mut probe_env = Vec::new();
            let xauth_str = xauth.to_string_lossy().into_owned();
            if xauth.is_file() {
                probe_env.push(("XAUTHORITY", xauth_str.as_str()));
            }
            let reachable = run_cmd("xdpyinfo", &["-display", &candidate], &probe_env, None)
                .is_ok()
                || run_cmd("xset", &["-display", &candidate, "q"], &probe_env, None).is_ok();
            if reachable {
                env_map.insert("DISPLAY".into(), candidate);
                if xauth.is_file() {
                    env_map.insert("XAUTHORITY".into(), xauth_str);
                }
                break;
            }
        }
    }

    if env_map.contains_key("DISPLAY") {
        env_map
            .entry("XDG_SESSION_TYPE".into())
            .or_insert_with(|| "x11".into());
        let default_xauth = home.join(".Xauthority");
        if !env_map.contains_key("XAUTHORITY") && default_xauth.is_file() {
            env_map.insert(
                "XAUTHORITY".into(),
                default_xauth.to_string_lossy().into_owned(),
            );
        }
    }

    env_map
}

pub fn detect_sunshine_encoder() -> (&'static str, Option<&'static str>) {
    let render_node = Path::new("/dev/dri/renderD128");
    if device_rw_accessible(render_node) {
        let vendor = fs::read_to_string("/sys/class/drm/renderD128/device/vendor")
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        // Intel (0x8086) and AMD (0x1002) use Mesa/iHD VA-API cleanly on Linux X11.
        if matches!(vendor.as_str(), "0x8086" | "0x1002") {
            return ("vaapi", Some("/dev/dri/renderD128"));
        }
    }
    ("software", None)
}

pub fn render_initial_sunshine_conf(
    home: &Path,
    port: u16,
    encoder: &str,
    adapter_name: Option<&str>,
) -> String {
    let sun_dir = home.join(".config/sunshine");
    let adapter_line = adapter_name
        .map(|a| format!("adapter_name = {a}\n"))
        .unwrap_or_default();
    format!(
        "# Generated by kite-setup; adopted into ~/.config/kite/node.json\n\
capture = x11\n\
encoder = {encoder}\n\
{adapter_line}address_family = ipv4\n\
bind_address = 0.0.0.0\n\
port = {port}\n\
upnp = disabled\n\
origin_web_ui_allowed = lan\n\
system_tray = disabled\n\
min_log_level = info\n\
dd_configuration_option = disabled\n\
lan_encryption_mode = 1\n\
wan_encryption_mode = 2\n\
file_apps = {}/apps.json\n\
file_state = {}/sunshine_state.json\n\
credentials_file = {}/web-credentials.json\n\
pkey = {}/credentials/cakey.pem\n\
cert = {}/credentials/cacert.pem\n\
log_path = {}/sunshine.log\n",
        sun_dir.display(),
        sun_dir.display(),
        sun_dir.display(),
        sun_dir.display(),
        sun_dir.display(),
        sun_dir.display(),
    )
}

pub fn ensure_sunshine_files(
    home: &Path,
    sunshine_bin: &Path,
    port: u16,
    encoder: &str,
    adapter_name: Option<&str>,
) -> Result<(bool, bool, bool)> {
    let sun_dir = home.join(".config/sunshine");
    fs::create_dir_all(&sun_dir)?;
    let _ = fs::set_permissions(&sun_dir, fs::Permissions::from_mode(0o700));

    let conf_path = sun_dir.join("sunshine.conf");
    let config_seeded = if !conf_path.exists() {
        let body = render_initial_sunshine_conf(home, port, encoder, adapter_name);
        atomic_write(&conf_path, body.as_bytes(), 0o600)?;
        true
    } else {
        false
    };

    let apps_path = sun_dir.join("apps.json");
    if !apps_path.exists() {
        let apps = json!({
            "env": {},
            "apps": [
                {
                    "name": "Desktop",
                    "image-path": "desktop.png"
                }
            ]
        });
        let formatted = format!("{}\n", serde_json::to_string_pretty(&apps)?);
        atomic_write(&apps_path, formatted.as_bytes(), 0o644)?;
    }

    let admin_creds_path = sun_dir.join("admin-credentials.json");
    if admin_creds_path.exists() {
        let _ = fs::set_permissions(&admin_creds_path, fs::Permissions::from_mode(0o600));
        return Ok((config_seeded, false, true));
    }

    // Only auto-seed Sunshine Web UI credentials when no existing web credentials exist yet,
    // so we never clobber a password a user manually configured earlier.
    let web_creds_exists = sun_dir
        .join("web-credentials.json")
        .metadata()
        .is_ok_and(|m| m.len() > 2);
    let state_has_creds = fs::read_to_string(sun_dir.join("sunshine_state.json"))
        .ok()
        .is_some_and(|s| s.contains("\"username\""));
    if web_creds_exists || state_has_creds {
        return Ok((config_seeded, false, false));
    }

    let username = "kite-admin";
    let password = random_hex(18)?;
    let workdir = appimage_root_for_binary(sunshine_bin);
    let mut cmd = std::process::Command::new(sunshine_bin);
    cmd.args([
        conf_path.to_string_lossy().as_ref(),
        "--creds",
        username,
        &password,
    ])
    .stdin(std::process::Stdio::null())
    .stdout(std::process::Stdio::piped())
    .stderr(std::process::Stdio::piped());
    if let Some(ref wd) = workdir {
        cmd.current_dir(wd);
    }
    let out = cmd.output()?;
    if !out.status.success() {
        let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
        eprintln!(
            "==> Warning: `sunshine --creds` exited with {:?} ({detail}); skipping auto-PIN credential seed",
            out.status.code()
        );
        return Ok((config_seeded, false, false));
    }

    let payload = format!(
        "{}\n",
        serde_json::to_string_pretty(&json!({
            "username": username,
            "password": password,
        }))?
    );
    atomic_write(&admin_creds_path, payload.as_bytes(), 0o600)?;
    Ok((config_seeded, true, true))
}

/// Reconciles `~/.config/kite/node.json` if it was created earlier before X11 or Sunshine
/// settings were populated, without overwriting any existing user settings.
pub fn reconcile_node_json(
    home: &Path,
    sunshine_bin: &Path,
    detected_env: &BTreeMap<String, String>,
    port: u16,
    encoder: &str,
    adapter_name: Option<&str>,
) -> Result<bool> {
    let node_json_path = home.join(".config/kite/node.json");
    if !node_json_path.exists() {
        return Ok(false);
    }
    let raw = fs::read_to_string(&node_json_path)?;
    let mut root: Value = serde_json::from_str(&raw)?;
    let Some(obj) = root.as_object_mut() else {
        return Ok(false);
    };
    let mut changed = false;

    let env_obj = obj
        .entry("environment")
        .or_insert_with(|| Value::Object(Map::new()));
    if let Some(env_map) = env_obj.as_object_mut() {
        for (k, v) in detected_env {
            let missing = env_map
                .get(k)
                .and_then(Value::as_str)
                .is_none_or(|s| s.trim().is_empty());
            if missing {
                env_map.insert(k.clone(), Value::String(v.clone()));
                changed = true;
            }
        }
    }

    let sun_dir = home.join(".config/sunshine");
    let default_settings = || {
        let mut s = Map::new();
        s.insert("capture".into(), Value::String("x11".into()));
        s.insert("encoder".into(), Value::String(encoder.into()));
        if let Some(adapter) = adapter_name {
            s.insert("adapter_name".into(), Value::String(adapter.into()));
        }
        s.insert("address_family".into(), Value::String("ipv4".into()));
        s.insert("bind_address".into(), Value::String("0.0.0.0".into()));
        s.insert("port".into(), Value::String(port.to_string()));
        s.insert("upnp".into(), Value::String("disabled".into()));
        s.insert("origin_web_ui_allowed".into(), Value::String("lan".into()));
        s.insert("system_tray".into(), Value::String("disabled".into()));
        s.insert(
            "dd_configuration_option".into(),
            Value::String("disabled".into()),
        );
        s.insert(
            "file_apps".into(),
            Value::String(sun_dir.join("apps.json").to_string_lossy().into_owned()),
        );
        s.insert(
            "file_state".into(),
            Value::String(
                sun_dir
                    .join("sunshine_state.json")
                    .to_string_lossy()
                    .into_owned(),
            ),
        );
        s.insert(
            "credentials_file".into(),
            Value::String(
                sun_dir
                    .join("web-credentials.json")
                    .to_string_lossy()
                    .into_owned(),
            ),
        );
        s
    };

    match obj.get_mut("sunshine") {
        None => {
            obj.insert(
                "sunshine".into(),
                json!({
                    "executable": sunshine_bin.to_string_lossy(),
                    "args": [],
                    "settings": default_settings(),
                }),
            );
            changed = true;
        }
        Some(sun_val) => {
            if let Some(sun_obj) = sun_val.as_object_mut() {
                let exe_missing = sun_obj
                    .get("executable")
                    .and_then(Value::as_str)
                    .is_none_or(|p| !Path::new(p).exists());
                if exe_missing {
                    sun_obj.insert(
                        "executable".into(),
                        Value::String(sunshine_bin.to_string_lossy().into_owned()),
                    );
                    changed = true;
                }
                let settings_val = sun_obj
                    .entry("settings")
                    .or_insert_with(|| Value::Object(Map::new()));
                if let Some(settings_map) = settings_val.as_object_mut()
                    && !settings_map.contains_key("capture")
                {
                    for (k, v) in default_settings() {
                        settings_map.entry(k).or_insert(v);
                    }
                    changed = true;
                }
            }
        }
    }

    if changed {
        let formatted = format!("{}\n", serde_json::to_string_pretty(&root)?);
        atomic_write(&node_json_path, formatted.as_bytes(), 0o600)?;
    }
    Ok(changed)
}

fn systemd_quote_arg(value: &str) -> String {
    let escaped = value
        .replace('%', "%%")
        .replace('$', "$$")
        .replace('\\', "\\\\")
        .replace('"', "\\\"");
    format!("\"{escaped}\"")
}

/// Ensures `50-kite-configuration.conf` exists for `app-dev.lizardbyte.app.Sunshine.service`
/// when `~/.config/kite/node.json` defines `sunshine` and `~/.local/bin/kite-node` is installed.
pub fn ensure_kite_sunshine_launcher_dropin(home: &Path) -> Result<bool> {
    let node_bin = home.join(".local/bin/kite-node");
    let config_path = home.join(".config/kite/node.json");
    if !node_bin.exists() || !config_path.exists() {
        return Ok(false);
    }
    let dropin_path = home
        .join(".config/systemd/user")
        .join(format!("{SUNSHINE_UNIT_NAME}.d/50-kite-configuration.conf"));
    if dropin_path.exists() {
        return Ok(false);
    }
    let content = format!(
        "[Service]\nExecStart=\nExecStart={} service-exec Sunshine --config {}\nExecStartPre=\n",
        systemd_quote_arg(&node_bin.to_string_lossy()),
        systemd_quote_arg(&config_path.to_string_lossy()),
    );
    atomic_write(&dropin_path, content.as_bytes(), 0o644)?;
    Ok(true)
}

/// Ensures AppImage-backed Sunshine has `WorkingDirectory=<appdir>` via a systemd user drop-in
/// even when `50-kite-configuration.conf` overrides `ExecStart`.
fn ensure_appimage_workdir_dropin(home: &Path, sunshine_bin: &Path) -> Result<bool> {
    let dropin_path = home
        .join(".config/systemd/user")
        .join(format!("{SUNSHINE_UNIT_NAME}.d/40-kite-workdir.conf"));
    if let Some(appdir) = appimage_root_for_binary(sunshine_bin) {
        let content = format!("[Service]\nWorkingDirectory={}\n", appdir.display());
        let existing = fs::read_to_string(&dropin_path).unwrap_or_default();
        if existing != content {
            atomic_write(&dropin_path, content.as_bytes(), 0o644)?;
            return Ok(true);
        }
    }
    Ok(false)
}

pub fn root_bootstrap_sunshine(target_user: &str, install_deb: bool) -> Result<Value> {
    if !is_root() {
        return Err(SetupError::Config(
            "`sunshine root-bootstrap` must run as root".into(),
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

    let mut deb_installed = false;
    if install_deb {
        let (deb_suffix, sha256) = detect_pinned_deb_asset()?;
        let deb_name = format!("sunshine_{PINNED_SUNSHINE_VERSION}-1%2B{deb_suffix}");
        let url = format!(
            "https://github.com/SunshineStream/Sunshine/releases/download/v{PINNED_SUNSHINE_VERSION}/{deb_name}"
        );
        eprintln!("==> Downloading official Sunshine .deb ({url})...");
        let bytes = http_get_bytes(&url, None)?;
        verify_sha256(&deb_name, &bytes, sha256)?;
        let tmp_deb = env::temp_dir().join(format!("kite-sunshine-{}.deb", random_hex(6)?));
        atomic_write(&tmp_deb, &bytes, 0o644)?;
        run_cmd_streaming("apt-get", &["update"], &root_env, None)?;
        let tmp_str = tmp_deb.to_string_lossy().into_owned();
        let res = run_cmd_streaming(
            "apt-get",
            &["install", "-y", "--no-install-recommends", &tmp_str],
            &root_env,
            None,
        );
        let _ = fs::remove_file(&tmp_deb);
        res?;
        deb_installed = true;
    }

    atomic_write(
        Path::new("/etc/modules-load.d/60-kite-sunshine.conf"),
        SUNSHINE_MODULES_CONF.as_bytes(),
        0o644,
    )?;
    for module in ["uinput", "uhid"] {
        let _ = run_cmd("modprobe", &[module], &root_env, None);
    }

    atomic_write(
        Path::new("/etc/udev/rules.d/60-kite-sunshine.rules"),
        SUNSHINE_UDEV_RULES.as_bytes(),
        0o644,
    )?;

    let mut added_groups = Vec::new();
    for grp in ["input", "video", "render"] {
        if run_cmd("getent", &["group", grp], &root_env, None).is_ok()
            && run_cmd("usermod", &["-aG", grp, target_user], &root_env, None).is_ok()
        {
            added_groups.push(grp.to_string());
        }
    }

    let _ = run_cmd("udevadm", &["control", "--reload-rules"], &root_env, None);
    for trigger_args in [
        &["trigger", "--property-match=DEVNAME=/dev/uinput"][..],
        &["trigger", "--property-match=DEVNAME=/dev/uhid"][..],
        &["trigger", "--subsystem-match=hidraw"][..],
        &["trigger", "--subsystem-match=input"][..],
        &["trigger", "--subsystem-match=drm"][..],
    ] {
        let _ = run_cmd("udevadm", trigger_args, &root_env, None);
    }

    Ok(json!({
        "ok": true,
        "debInstalled": deb_installed,
        "udevRules": "/etc/udev/rules.d/60-kite-sunshine.rules",
        "modulesLoad": "/etc/modules-load.d/60-kite-sunshine.conf",
        "groupsEnsured": added_groups,
    }))
}

fn detect_pinned_deb_asset() -> Result<(&'static str, &'static str)> {
    let text = fs::read_to_string("/etc/os-release")?;
    let mut map = BTreeMap::new();
    for line in text.lines() {
        if let Some((k, v)) = line.trim().split_once('=') {
            map.insert(
                k.trim().to_string(),
                v.trim().trim_matches('"').trim_matches('\'').to_string(),
            );
        }
    }
    let id = map.get("ID").map(String::as_str).unwrap_or("");
    let version_id = map.get("VERSION_ID").map(String::as_str).unwrap_or("");
    let codename = map
        .get("VERSION_CODENAME")
        .map(String::as_str)
        .unwrap_or("");
    if env::consts::ARCH != "x86_64" {
        return Err(SetupError::Config(
            "pinned .deb install currently targets amd64; omit `--install-deb` to use AppImage"
                .into(),
        ));
    }
    match (id, version_id, codename) {
        ("ubuntu", "24.04", _) | ("ubuntu", _, "noble") => {
            Ok(("ubuntu24.04_amd64.deb", PINNED_DEB_UBUNTU2404_AMD64_SHA256))
        }
        ("ubuntu", "22.04", _) | ("ubuntu", _, "jammy") => {
            Ok(("ubuntu22.04_amd64.deb", PINNED_DEB_UBUNTU2204_AMD64_SHA256))
        }
        ("debian", "13", _) | ("debian", _, "trixie") => Ok((
            "debiantrixie_amd64.deb",
            PINNED_DEB_DEBIAN_TRIXIE_AMD64_SHA256,
        )),
        _ => Err(SetupError::Config(format!(
            "no pinned Sunshine .deb for {id} {version_id} ({codename}); omit `--install-deb` to use the universal AppImage runtime"
        ))),
    }
}

pub fn probe_kite_sunshine_status(home: &Path, fallback_port: u16) -> (bool, u16, Option<String>) {
    let kite_bin = home.join(".local/bin/kite");
    if kite_bin.exists()
        && let Ok(out) = run_cmd(
            &kite_bin.to_string_lossy(),
            &["status", "--refresh"],
            &[],
            None,
        )
        && let Ok(val) = serde_json::from_slice::<Value>(&out.stdout)
        && let Some(sun) = val.get("sunshine")
    {
        let avail = sun
            .get("available")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let port = sun
            .get("port")
            .and_then(Value::as_u64)
            .and_then(|p| u16::try_from(p).ok())
            .unwrap_or(fallback_port);
        let state = sun
            .get("state")
            .or_else(|| sun.get("reason"))
            .and_then(Value::as_str)
            .map(ToString::to_string);
        return (avail, port, state);
    }
    (false, fallback_port, None)
}

#[derive(Debug, Clone)]
pub struct PreparedSunshine {
    pub binary_path: PathBuf,
    pub binary_installed: bool,
    pub unit_path: PathBuf,
    pub config_seeded: bool,
    pub credentials_seeded: bool,
    pub auto_pin_ready: bool,
    pub detected_env: BTreeMap<String, String>,
}

/// Runs pre-installer Sunshine & base-unit preparation so `install.js --enable` adopts a
/// complete, ready Sunshine setup on both fresh and existing Linux desktop hosts.
pub fn prepare_sunshine_before_host_install(
    home: &Path,
    herdr_bin: &Path,
    options: &SunshineSetupOptions,
) -> Result<PreparedSunshine> {
    let port = if options.port == 0 {
        DEFAULT_SUNSHINE_PORT
    } else {
        options.port
    };
    if options.setup_input_rules && !uinput_ready() {
        let exe = env::current_exe()?;
        let user = crate::current_username();
        run_privileged(
            &exe,
            &["sunshine", "root-bootstrap", "--user", &user],
            "Configuring /dev/uinput & /dev/uhid permissions and input/render groups for Sunshine",
        )?;
    }

    let (binary_path, binary_installed) = ensure_sunshine_binary(home, options.force_install)?;
    let (_herdr_unit, unit_path, units_created) =
        ensure_base_user_units(home, herdr_bin, &binary_path)?;
    let workdir_changed = ensure_appimage_workdir_dropin(home, &binary_path)?;
    if units_created || workdir_changed {
        let _ = run_cmd("systemctl", &["--user", "daemon-reload"], &[], None);
    }

    let detected_env = detect_x11_environment(home);
    let (encoder, adapter) = detect_sunshine_encoder();
    let (config_seeded, credentials_seeded, auto_pin_ready) =
        ensure_sunshine_files(home, &binary_path, port, encoder, adapter)?;

    Ok(PreparedSunshine {
        binary_path,
        binary_installed,
        unit_path,
        config_seeded,
        credentials_seeded,
        auto_pin_ready,
        detected_env,
    })
}

/// Finalizes `node.json` reconciliation, ensures Sunshine user unit is started when X11 is active,
/// and waits up to 6 seconds for first-boot Sunshine `/serverinfo` readiness.
pub fn finalize_sunshine_after_host_install(
    home: &Path,
    prepared: &PreparedSunshine,
    requested_port: u16,
) -> Result<SunshineReport> {
    let port = if requested_port == 0 {
        DEFAULT_SUNSHINE_PORT
    } else {
        requested_port
    };
    let (encoder, adapter) = detect_sunshine_encoder();
    let node_changed = reconcile_node_json(
        home,
        &prepared.binary_path,
        &prepared.detected_env,
        port,
        encoder,
        adapter,
    )?;
    let dropin_changed = ensure_appimage_workdir_dropin(home, &prepared.binary_path)?;
    let launcher_changed = ensure_kite_sunshine_launcher_dropin(home)?;

    if dropin_changed || launcher_changed {
        let _ = run_cmd("systemctl", &["--user", "daemon-reload"], &[], None);
    }
    if node_changed || prepared.credentials_seeded || dropin_changed || launcher_changed {
        if prepared.detected_env.contains_key("DISPLAY") {
            let _ = run_cmd(
                "systemctl",
                &["--user", "restart", SUNSHINE_UNIT_NAME],
                &[],
                None,
            );
        }
        let kite_bin = home.join(".local/bin/kite");
        if kite_bin.exists() {
            let _ = run_cmd(&kite_bin.to_string_lossy(), &["ensure", "all"], &[], None);
        }
    }

    let (mut available, mut effective_port, mut state) = probe_kite_sunshine_status(home, port);
    if !available && prepared.detected_env.contains_key("DISPLAY") {
        // First-time Sunshine startup generates RSA self-signed TLS certs before binding :47989.
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(6);
        while std::time::Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(250));
            let (a, p, s) = probe_kite_sunshine_status(home, port);
            available = a;
            effective_port = p;
            state = s;
            if available {
                break;
            }
        }
    }

    Ok(SunshineReport {
        binary_path: prepared.binary_path.to_string_lossy().into_owned(),
        binary_installed: prepared.binary_installed,
        unit_path: prepared.unit_path.to_string_lossy().into_owned(),
        config_seeded: prepared.config_seeded,
        credentials_seeded: prepared.credentials_seeded,
        auto_pin_ready: prepared.auto_pin_ready,
        uinput_accessible: device_rw_accessible(Path::new("/dev/uinput")),
        uhid_accessible: device_rw_accessible(Path::new("/dev/uhid")),
        render_accessible: device_rw_accessible(Path::new("/dev/dri/renderD128")),
        detected_display: prepared.detected_env.get("DISPLAY").cloned(),
        encoder: encoder.to_string(),
        available,
        port: effective_port,
        state,
    })
}

pub fn setup_sunshine_standalone(options: &SunshineSetupOptions) -> Result<SunshineReport> {
    let home = user_home()?;
    let herdr_bin = find_in_path("herdr", &[home.join(".local/bin")])
        .unwrap_or_else(|| home.join(".local/bin/herdr"));
    let prepared = prepare_sunshine_before_host_install(&home, &herdr_bin, options)?;
    finalize_sunshine_after_host_install(&home, &prepared, options.port)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_sunshine_conf_and_reconciles_incomplete_node_json() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let sun_bin = home.join(".local/bin/sunshine");
        atomic_write(&sun_bin, b"#!/bin/sh\nexit 0\n", 0o755).unwrap();

        let conf = render_initial_sunshine_conf(home, 47989, "vaapi", Some("/dev/dri/renderD128"));
        assert!(conf.contains("capture = x11\n"));
        assert!(conf.contains("encoder = vaapi\n"));
        assert!(conf.contains("adapter_name = /dev/dri/renderD128\n"));
        assert!(conf.contains("port = 47989\n"));

        // Simulate an incomplete node.json created before X11 or Sunshine existed
        let node_json_path = home.join(".config/kite/node.json");
        atomic_write(
            &node_json_path,
            br#"{
  "node_id": "test-node",
  "environment": {
    "PATH": "/usr/bin"
  },
  "sunshine": {
    "executable": "/nonexistent/sunshine",
    "args": [],
    "settings": {
      "port": "47989"
    }
  },
  "configuration_version": 1
}"#,
            0o600,
        )
        .unwrap();

        let mut detected = BTreeMap::new();
        detected.insert("DISPLAY".into(), ":10".into());
        detected.insert("XDG_SESSION_TYPE".into(), "x11".into());

        let changed = reconcile_node_json(
            home,
            &sun_bin,
            &detected,
            47989,
            "vaapi",
            Some("/dev/dri/renderD128"),
        )
        .unwrap();
        assert!(changed);

        let updated: Value = serde_json::from_slice(&fs::read(&node_json_path).unwrap()).unwrap();
        assert_eq!(updated["environment"]["DISPLAY"], ":10");
        assert_eq!(
            updated["sunshine"]["executable"],
            sun_bin.to_string_lossy().as_ref()
        );
        assert_eq!(updated["sunshine"]["settings"]["capture"], "x11");
        assert_eq!(updated["sunshine"]["settings"]["encoder"], "vaapi");

        // Second run must be idempotent (`changed == false`)
        let changed_again = reconcile_node_json(
            home,
            &sun_bin,
            &detected,
            47989,
            "vaapi",
            Some("/dev/dri/renderD128"),
        )
        .unwrap();
        assert!(!changed_again);
    }

    #[test]
    fn seeds_fresh_home_units_credentials_and_launcher_dropin() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        let appdir = home.join(".local/lib/sunshine/2026.914.233613");
        fs::create_dir_all(appdir.join("usr/share/sunshine")).unwrap();
        let real_bin = appdir.join("usr/bin/sunshine");
        let creds_log = home.join("creds-invoked.txt");
        let mock_script = format!(
            "#!/bin/sh\nif [ \"$2\" = \"--creds\" ]; then printf '%s:%s' \"$3\" \"$4\" > '{}'; fi\nexit 0\n",
            creds_log.display()
        );
        atomic_write(&real_bin, mock_script.as_bytes(), 0o755).unwrap();
        let sun_link = home.join(".local/bin/sunshine");
        atomic_symlink(&sun_link, &real_bin).unwrap();
        let herdr_bin = home.join(".local/bin/herdr");
        atomic_write(&herdr_bin, b"#!/bin/sh\nexit 0\n", 0o755).unwrap();
        let node_bin = home.join(".local/bin/kite-node");
        atomic_write(&node_bin, b"#!/bin/sh\nexit 0\n", 0o755).unwrap();

        let (h_unit, s_unit, created) =
            ensure_base_user_units(home, &herdr_bin, &sun_link).unwrap();
        assert!(created);
        assert!(h_unit.is_file());
        assert!(s_unit.is_file());
        let canonical_appdir = fs::canonicalize(&appdir).unwrap();
        assert!(
            fs::read_to_string(&s_unit)
                .unwrap()
                .contains(&format!("WorkingDirectory={}", canonical_appdir.display()))
        );

        let (cfg_seeded, creds_seeded, auto_pin) =
            ensure_sunshine_files(home, &sun_link, 47989, "software", None).unwrap();
        assert!(cfg_seeded);
        assert!(creds_seeded);
        assert!(auto_pin);

        let admin_path = home.join(".config/sunshine/admin-credentials.json");
        assert_eq!(
            fs::metadata(&admin_path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let admin_json: Value = serde_json::from_slice(&fs::read(&admin_path).unwrap()).unwrap();
        assert_eq!(admin_json["username"], "kite-admin");
        let logged = fs::read_to_string(&creds_log).unwrap();
        assert_eq!(
            logged,
            format!("kite-admin:{}", admin_json["password"].as_str().unwrap())
        );

        atomic_write(
            &home.join(".config/kite/node.json"),
            b"{\"configuration_version\":1}\n",
            0o600,
        )
        .unwrap();
        assert!(ensure_kite_sunshine_launcher_dropin(home).unwrap());
        assert!(!ensure_kite_sunshine_launcher_dropin(home).unwrap());
    }
}
