use crate::{Result, SetupError, atomic_write, run_cmd, user_home};
use serde_json::{Value, json};
use std::{env, fs, path::Path};

const SERVICE: &str = "kite-proactive.service";
const TIMER: &str = "kite-proactive.timer";
const TIMER_TEXT: &str = "[Unit]
Description=Check the Kite proactive schedule

[Timer]
OnStartupSec=2min
OnUnitInactiveSec=2min
AccuracySec=10s

[Install]
WantedBy=timers.target
";

fn unit_arg(path: &Path) -> Result<String> {
    let Some(s) = path
        .to_str()
        .filter(|s| path.is_absolute() && !s.chars().any(char::is_control))
    else {
        return Err(SetupError::Config(
            "timer requires absolute UTF-8 paths".into(),
        ));
    };
    Ok(s.replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('%', "%%")
        .replace('$', "$$"))
}

pub(super) fn install(dir: &Path) -> Result<Value> {
    let units = user_home()?.join(".config/systemd/user");
    let service = format!(
        r#"[Unit]
Description=Advance the Kite proactive schedule
After=network-online.target kite-acp.service kite-antigravity-dbus.service

[Service]
Type=oneshot
UMask=0077
Nice=10
EnvironmentFile=-%h/.config/kite/harness.env
Environment=PATH=%h/.local/bin:%h/.cargo/bin:/usr/local/bin:/usr/bin:/bin
TimeoutStartSec=20min
ExecStart="{}" proactive tick --state-dir "{}"
"#,
        unit_arg(&env::current_exe()?)?,
        unit_arg(dir)?
    );
    atomic_write(&units.join(SERVICE), service.as_bytes(), 0o600)?;
    atomic_write(&units.join(TIMER), TIMER_TEXT.as_bytes(), 0o600)?;
    run_cmd("systemctl", &["--user", "daemon-reload"], &[], None)?;
    run_cmd(
        "systemctl",
        &["--user", "enable", "--now", TIMER],
        &[],
        None,
    )?;
    Ok(json!({"timer":TIMER, "enabled":true}))
}

pub(super) fn uninstall() -> Result<Value> {
    let units = user_home()?.join(".config/systemd/user");
    if units.join(TIMER).exists() {
        run_cmd(
            "systemctl",
            &["--user", "disable", "--now", TIMER],
            &[],
            None,
        )?;
        fs::remove_file(units.join(TIMER))?;
    }
    if units.join(SERVICE).exists() {
        fs::remove_file(units.join(SERVICE))?;
    }
    run_cmd("systemctl", &["--user", "daemon-reload"], &[], None)?;
    Ok(json!({"timer":TIMER,"enabled":false}))
}
