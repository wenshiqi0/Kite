//! Optional single coordinator for RFC 0043. The normal Auto-Dream timer only
//! produces proposals. A separate timer admits and monitors one turn at a time.
pub(crate) mod board;
mod daily;
mod driver;
mod plan;
mod timer;

use crate::{
    Result, SetupError, atomic_write,
    outline::{
        auto_dream::default_auto_dream_state_dir,
        schema::{format_unix_secs_utc, unix_now_secs},
    },
    user_home,
};
use kite_proactive::{Action, Activity, Config, Schedule};
pub(crate) use plan::Planner;
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

fn read_private(path: &Path, limit: u64) -> Result<Option<Vec<u8>>> {
    let meta = match fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        result => result?,
    };
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 || meta.len() > limit {
        return Err(SetupError::Config(format!(
            "expected a bounded private file at {}",
            path.display()
        )));
    }
    Ok(Some(fs::read(path)?))
}

fn load_config() -> Result<Option<Config>> {
    let path = user_home()?.join(".config/kite/proactive.json");
    let Some(bytes) = read_private(&path, 256 * 1024)? else {
        return Ok(None);
    };
    let cfg: Config = serde_json::from_slice(&bytes)?;
    cfg.validate()?;
    Ok(Some(cfg))
}

fn read_schedule(dir: &Path) -> Result<Schedule> {
    match read_private(&dir.join("schedule.json"), 8 * 1024 * 1024)? {
        Some(bytes) => {
            let mut schedule: Schedule = serde_json::from_slice(&bytes)?;
            schedule.board.separate_history();
            Ok(schedule)
        }
        None => Ok(Schedule::default()),
    }
}

struct Store {
    _lock: File,
    path: PathBuf,
    schedule: Schedule,
}

impl Store {
    fn lock(dir: &Path) -> Result<Self> {
        fs::create_dir_all(dir)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(dir.join("schedule.lock"))?;
        lock.lock()?;
        Ok(Self {
            _lock: lock,
            path: dir.join("schedule.json"),
            schedule: read_schedule(dir)?,
        })
    }

    fn save(&self) -> Result<()> {
        atomic_write(
            &self.path,
            &serde_json::to_vec_pretty(&self.schedule)?,
            0o600,
        )?;
        File::open(self.path.parent().unwrap())?.sync_all()?;
        Ok(())
    }
}

fn next(schedule: &Schedule, config: &Config) -> Action {
    if config.projects.is_empty() {
        return Action::Idle;
    }
    let action = schedule.next(unix_now_secs(), config, Activity::Unknown);
    if action == Action::Unknown {
        let activity = driver::activity(config).unwrap_or(Activity::Unknown);
        schedule.next(unix_now_secs(), config, activity)
    } else {
        action
    }
}

fn tick(dir: &Path, dry_run: bool) -> Result<Value> {
    let Some(config) = load_config()? else {
        return Ok(json!({"action":"disabled"}));
    };
    if dry_run {
        let schedule = read_schedule(dir)?;
        return Ok(describe(&schedule, next(&schedule, &config)));
    }
    let mut store = Store::lock(dir)?;
    let action = next(&store.schedule, &config);
    if let Action::Prepare(index) | Action::Finish(index) | Action::Observe(index) = action {
        if action == Action::Observe(index) {
            driver::observe(&mut store.schedule.tasks[index])?;
        } else {
            if load_config()?.as_ref() != Some(&config) {
                return Ok(json!({"action":"configuration_changed"}));
            }
            driver::dispatch(&mut store, index, &config)?;
        }
        store.save()?;
    }
    let mut report = describe(&store.schedule, action);
    if let Some(cfg) = &config.daily {
        let now = unix_now_secs();
        let execution_enabled = !config.projects.is_empty();
        report["summary"] = daily::summarize(&mut store, dir, cfg, now)?;
        let outcome = board::sync(&mut store, cfg, execution_enabled, now)?;
        report["sync"] = outcome.sync;
        let reminder =
            board::finalize_delivery(outcome.cache_error, board::remind(&mut store, cfg, now))?;
        report["reminder"] = json!(reminder);
    }
    Ok(report)
}

fn describe(schedule: &Schedule, action: Action) -> Value {
    match action {
        Action::Prepare(i) | Action::Finish(i) | Action::Observe(i) => {
            let task = &schedule.tasks[i];
            json!({"action": match action { Action::Prepare(_) => "prepare", Action::Finish(_) => "finish", _ => "observe" },
                "id": task.id, "stage": task.stage, "detail": task.detail})
        }
        Action::WaitUntil(time) => json!({"action":"wait_until","at":format_unix_secs_utc(time)}),
        _ => json!(action),
    }
}

pub fn cli(args: &[String]) -> Result<Value> {
    let dir = default_auto_dream_state_dir()?;
    let (args, dir) = match args {
        [rest @ .., opt, path] if opt == "--state-dir" => {
            (rest, crate::expand_tilde(path, &user_home()?))
        }
        _ => (args, dir),
    };
    let args: Vec<_> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["status"] | [] => {
            let config = load_config()?;
            let mut schedule = read_schedule(&dir)?;
            schedule
                .tasks
                .sort_by_key(|t| (t.stage.terminal(), t.scheduled_for));
            let tasks: Vec<_> = schedule
                .tasks
                .iter()
                .map(|t| {
                    let mut row = json!(t);
                    row["scheduled_at"] = json!(format_unix_secs_utc(t.scheduled_for));
                    row["configuration_matches"] =
                        json!(config.as_ref().is_some_and(|c| t.authorized(c)));
                    row
                })
                .collect();
            let daily = config.as_ref().and_then(|c| c.daily.as_ref());
            let mut board = json!(schedule.board);
            board.as_object_mut().unwrap().remove("history");
            Ok(json!({
                "enabled":config.is_some(),
                "execution_enabled":config.as_ref().is_some_and(|c| !c.projects.is_empty()),
                "daily":daily, "tasks":tasks,"board":board
            }))
        }
        ["tick"] => tick(&dir, false),
        ["today"] | ["today", "--preview"] | ["today", "--reviewed"] => {
            use std::io::Read;
            let cfg = load_config()?
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let execution_enabled = !cfg.projects.is_empty();
            let daily = cfg
                .daily
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let mut input = String::new();
            let reviewed = if args.get(1) == Some(&"--reviewed") {
                std::io::stdin().take(32769).read_to_string(&mut input)?;
                if input.len() > 32768 {
                    return Err(SetupError::Config("daily changes too large".into()));
                }
                let changes: Vec<Value> = serde_json::from_str(&input)?;
                Some(serde_json::to_string(&changes)?)
            } else {
                None
            };
            daily::today(
                &dir,
                &daily,
                execution_enabled,
                unix_now_secs(),
                reviewed.as_deref(),
                args.get(1) == Some(&"--preview"),
            )
        }
        ["tick", "--dry-run"] => tick(&dir, true),
        ["carry", "--reviewed", artifact] => {
            use std::io::Read;
            let cfg = load_config()?
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let execution_enabled = !cfg.projects.is_empty();
            let daily = cfg
                .daily
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let proof = read_private(Path::new(artifact), 1024 * 1024)?
                .ok_or_else(|| SetupError::Config("missing reviewed checklist".into()))?;
            let evidence = std::str::from_utf8(&proof)
                .map_err(|_| SetupError::Config("expected UTF-8 checklist".into()))?;
            let mut input = String::new();
            std::io::stdin().take(262145).read_to_string(&mut input)?;
            if input.len() > 262144 {
                return Err(SetupError::Config("handoff too large".into()));
            }
            let rows = serde_json::from_str(&input)?;
            let mut store = Store::lock(&dir)?;
            let now = unix_now_secs();
            let added = store.schedule.board.carry(rows, evidence, now)?;
            if added > 0 {
                store.save()?;
            }
            let outcome = board::sync(&mut store, &daily, execution_enabled, now)?;
            if let Some(err) = outcome.cache_error {
                return Err(err);
            }
            Ok(
                json!({"added":added,"open":store.schedule.board.open().count(),"sync":outcome.sync,"url":store.schedule.board.url}),
            )
        }
        ["sync"] | ["close", _] => {
            let cfg = load_config()?
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let execution_enabled = !cfg.projects.is_empty();
            let daily = cfg
                .daily
                .ok_or_else(|| SetupError::Config("configure proactive.daily first".into()))?;
            let mut store = Store::lock(&dir)?;
            let now = unix_now_secs();
            if let Some(id) = args.get(1) {
                store.schedule.board.close(
                    id.parse()
                        .map_err(|_| SetupError::Config("invalid todo ID".into()))?,
                    now,
                )?;
                store.save()?;
            }
            store.schedule.board.retry_after = 0;
            let outcome = board::sync(&mut store, &daily, execution_enabled, now)?;
            if let Some(err) = outcome.cache_error {
                return Err(err);
            }
            Ok(
                json!({"sync":outcome.sync,"url":store.schedule.board.url,"open":store.schedule.board.open().count()}),
            )
        }
        ["approve", id, _] | ["reject", id] => {
            let mut store = Store::lock(&dir)?;
            store.schedule.decide(id, args.get(2).copied())?;
            store.save()?;
            Ok(json!({"id":id, "decision":args[0]}))
        }
        ["install"] => {
            load_config()?.ok_or_else(|| {
                SetupError::Config("configure ~/.config/kite/proactive.json first".into())
            })?;
            timer::install(&dir)
        }
        ["uninstall"] => timer::uninstall(),
        _ => Err(SetupError::Config(
            "invalid proactive command, see kite-setup --help".into(),
        )),
    }
}
