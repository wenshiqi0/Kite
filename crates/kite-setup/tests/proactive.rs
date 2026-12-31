//! Exercise the installed CLI contract in a private HOME with no network,
//! live model, host service or user catalog. Worktree and revisions are real.
use kite_setup::{
    atomic_write,
    outline::{KnowledgeMetadata, format_knowledge_markdown_v2, utc_now_iso8601},
};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    process::{Command, Output},
};
use tempfile::{TempDir, tempdir};

struct Fixture(TempDir);
impl Fixture {
    fn new(mode: &str) -> Self {
        let f = Self(tempdir().unwrap());
        let home = f.0.path();
        for bin in ["curl", "agy", "kite", "systemctl"] {
            atomic_write(
                &home.join(".local/bin").join(bin),
                include_bytes!("fixtures/proactive.py"),
                0o700,
            )
            .unwrap();
        }
        let cfg = json!({"local_peer":"local","activity_peers":["other"],"idle_minutes":15,
            "projects":{"app":{"repo_root":home.join("app"),"base_ref":"main","scope":"Greeting",
                "mode":mode,"finish":"FINAL_STEP","check":"test -f hello","finish_check":"test -s hello"}}});
        atomic_write(
            &home.join(".config/kite/proactive.json"),
            cfg.to_string().as_bytes(),
            0o600,
        )
        .unwrap();
        let doc = format_knowledge_markdown_v2(
            &KnowledgeMetadata {
                id: "app-goal".into(),
                kind: Some("project_state".into()),
                status: "verified".into(),
                project: "app".into(),
                author: "test".into(),
                tags: vec![],
                updated_at: utc_now_iso8601(),
                trigger: "Greeting milestone".into(),
                summary: "Add hello".into(),
                sources: vec!["README.md".into()],
                code_refs: vec![],
                supersedes: vec![],
                superseded_by: None,
                legacy: false,
            },
            "Add a greeting.",
        );
        fs::write(home.join("goal"), doc).unwrap();
        f.scenario("quiet");
        f
    }

    fn scenario(&self, value: &str) {
        fs::write(self.0.path().join("scenario"), value).unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        let home = self.0.path();
        Command::new(std::env::var_os("CARGO_BIN_EXE_kite-setup").unwrap())
            .env_clear()
            .env("HOME", home)
            .env(
                "PATH",
                format!("{}/.local/bin:/usr/bin:/bin", home.display()),
            )
            .env("OUTLINE_URL", "https://outline.invalid")
            .env("OUTLINE_API_KEY", "test")
            .current_dir(home)
            .args(args)
            .output()
            .unwrap()
    }

    fn ok(&self, args: &[&str]) -> Value {
        let out = self.run(args);
        assert!(
            out.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice(&out.stdout).unwrap()
    }

    fn plan(&self) {
        let result = self.ok(&["outline", "auto-dream", "run"]);
        assert_eq!(result["selected_sessions"], 0);
        assert_eq!(result["pre_audit_actionable"], 0);
        assert_eq!(result["schedule"]["added"], 1, "{result}");
        assert_eq!(result["runner_output"], "Consolidated.");
        assert_eq!(self.task()["stage"], "scheduled");
    }

    fn tick(&self) -> Value {
        self.ok(&["proactive", "tick"])
    }
    fn task(&self) -> Value {
        self.ok(&["proactive", "status"])["tasks"][0].clone()
    }
}

#[test]
fn review_waits_for_exact_commit_across_restarts_and_human_activity() {
    let f = Fixture::new("review");
    f.plan();
    assert_eq!(
        f.ok(&["outline", "auto-dream", "run"])["outcome"],
        "skipped_cooldown"
    );
    for (scenario, action) in [
        ("busy", "busy"),
        ("recent", "wait_until"),
        ("offline", "unknown"),
    ] {
        f.scenario(scenario);
        assert_eq!(f.tick()["action"], action);
    }
    f.scenario("quiet");
    assert_eq!(
        f.ok(&["proactive", "tick", "--dry-run"])["action"],
        "prepare"
    );
    assert!(!f.0.path().join("wt").exists());
    f.scenario("return");
    assert_eq!(f.tick()["stage"], "scheduled");
    assert!(!f.0.path().join("sent-0").exists());
    f.scenario("quiet");
    assert_eq!(f.tick()["stage"], "preparing");
    f.scenario("question");
    assert_eq!(f.tick()["detail"], "waiting_question");
    f.scenario("busy");
    assert_eq!(f.tick()["stage"], "awaiting_approval");
    f.scenario("quiet");
    assert_eq!(f.tick()["action"], "attention");
    assert!(!f.0.path().join("sent-1").exists());
    let t = f.task();
    let id = t["id"].as_str().unwrap();
    let sha = t["revision"].as_str().unwrap();
    assert!(
        !f.run(&["proactive", "approve", id, t["base_sha"].as_str().unwrap()])
            .status
            .success()
    );
    f.ok(&["proactive", "approve", id, sha]);
    assert_eq!(f.tick()["stage"], "finishing");
    assert_eq!(f.tick()["stage"], "completed");
    assert_eq!(f.tick()["action"], "idle");
    assert!(!f.0.path().join("app/hello").exists());
    let schedule =
        f.0.path()
            .join(".local/state/kite/auto-dream/schedule.json");
    assert_eq!(
        fs::metadata(schedule).unwrap().permissions().mode() & 0o777,
        0o600
    );
}

#[test]
fn automatic_finish_is_still_gated_by_presence_and_proof() {
    let f = Fixture::new("auto");
    f.plan();
    assert_eq!(f.tick()["stage"], "preparing");
    assert_eq!(f.tick()["stage"], "ready");
    f.scenario("busy");
    assert_eq!(f.tick()["action"], "busy");
    f.scenario("quiet");
    assert_eq!(f.tick()["stage"], "finishing");
    assert_eq!(f.tick()["stage"], "completed");
    for failure in ["bad_check", "failed", "dirty"] {
        let f = Fixture::new("auto");
        f.plan();
        f.tick();
        f.scenario(failure);
        if failure == "dirty" {
            fs::write(f.0.path().join("wt/hello"), "manual edit").unwrap();
        }
        assert_eq!(f.tick()["stage"], "blocked");
        assert_eq!(f.tick()["action"], "attention");
        assert!(!f.0.path().join("sent-1").exists());
    }
}

#[test]
fn ambiguous_submit_never_replays_and_rejection_preserves_work() {
    let f = Fixture::new("auto");
    f.plan();
    f.scenario("lost");
    assert!(!f.run(&["proactive", "tick"]).status.success());
    f.scenario("quiet");
    assert_eq!(f.tick()["detail"], "delivery_unconfirmed");
    assert_eq!(f.tick()["action"], "attention");
    assert!(!f.0.path().join("sent-1").exists());
    f.ok(&["proactive", "reject", f.task()["id"].as_str().unwrap()]);
    assert_eq!(f.tick()["action"], "idle");
    assert!(f.0.path().join("wt/hello").is_file());
}

#[test]
fn no_enqueue_on_preview_error_bad_proposal_or_disabled_config() {
    let f = Fixture::new("review");
    assert_eq!(
        f.ok(&["outline", "auto-dream", "run", "--dry-run"])["outcome"],
        "dry_run"
    );
    assert_eq!(
        f.ok(&["outline", "auto-dream", "run", "--harvest-only"])["outcome"],
        "harvest_only"
    );
    f.scenario("sync_error");
    assert!(!f.run(&["outline", "auto-dream", "run"]).status.success());
    assert!(f.task().is_null());
    f.scenario("invalid");
    let report = f.ok(&["outline", "auto-dream", "run"]);
    assert_eq!(report["outcome"], "completed");
    assert_eq!(report["schedule"]["outcome"], "invalid_plan");
    assert!(f.task().is_null());
    let path = f.0.path().join(".config/kite/proactive.json");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(!f.run(&["proactive", "tick"]).status.success());
    fs::remove_file(path).unwrap();
    assert_eq!(f.tick()["action"], "disabled");
}

#[test]
fn recovers_confirmed_delivery_without_replaying_either_turn() {
    let f = Fixture::new("auto");
    f.plan();
    for (running, done) in [("preparing", "ready"), ("finishing", "completed")] {
        f.scenario("lost");
        assert!(!f.run(&["proactive", "tick"]).status.success());
        f.scenario("recover");
        assert_eq!(f.tick()["stage"], running);
        assert_eq!(f.tick()["stage"], done);
    }
    assert_eq!(f.tick()["action"], "idle");
    assert!(!f.0.path().join("sent-2").exists());
}

#[test]
fn changed_goal_or_commit_stops_dispatch_even_after_approval() {
    for change in ["goal", "commit"] {
        let f = Fixture::new("review");
        f.plan();
        f.tick();
        f.tick();
        let task = f.task();
        f.ok(&[
            "proactive",
            "approve",
            task["id"].as_str().unwrap(),
            task["revision"].as_str().unwrap(),
        ]);
        if change == "goal" {
            fs::write(f.0.path().join("goal"), "Goal withdrawn").unwrap();
            assert_eq!(f.tick()["stage"], "superseded");
        } else {
            assert!(
                Command::new("git")
                    .env_clear()
                    .env("HOME", f.0.path())
                    .env("PATH", "/usr/bin:/bin")
                    .current_dir(f.0.path().join("wt"))
                    .args([
                        "-c",
                        "user.name=Test",
                        "-c",
                        "user.email=test@example.org",
                        "commit",
                        "-qm",
                        "new",
                        "--allow-empty"
                    ])
                    .status()
                    .unwrap()
                    .success()
            );
            assert_eq!(f.tick()["detail"], "workspace_changed_or_dirty");
        }
        assert!(!f.0.path().join("sent-1").exists());
    }
}

#[test]
fn incremental_human_request_is_an_independent_source() {
    use std::time::{Duration, SystemTime};
    let f = Fixture::new("review");
    f.scenario("session");
    let path =
        f.0.path()
            .join(".gemini/antigravity-cli/brain/request/.system_generated/logs/transcript.jsonl");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut file = fs::File::create(&path).unwrap();
    use std::io::Write;
    for row in [
        json!({"source":"USER_EXPLICIT", "type":"USER_INPUT","content":"Finish https://github.com/wenshiqi0/app/pull/5"}),
        json!({"type":"PLANNER_RESPONSE","content":"Still missing the greeting. ".repeat(10)}),
    ] {
        writeln!(file, "{row}").unwrap();
    }
    file.set_modified(SystemTime::now() - Duration::from_secs(1200))
        .unwrap();
    let result = f.ok(&["outline", "auto-dream", "run"]);
    assert_eq!(result["selected_sessions"], 1);
    assert_eq!(result["schedule"]["added"], 1);
    assert!(
        f.task()["source"]["key"]
            .as_str()
            .unwrap()
            .ends_with(":antigravity:request")
    );
    assert_eq!(f.tick()["stage"], "preparing");
    assert_eq!(f.tick()["stage"], "awaiting_approval");
}

#[test]
fn installing_and_removing_the_tick_timer_leaves_dream_and_queue_intact() {
    let f = Fixture::new("review");
    f.plan();
    let units = f.0.path().join(".config/systemd/user");
    f.ok(&["proactive", "install"]);
    let service = units.join("kite-proactive.service");
    assert!(
        fs::read_to_string(&service)
            .unwrap()
            .contains("proactive tick")
    );
    assert!(units.join("kite-proactive.timer").exists());
    f.ok(&["proactive", "uninstall"]);
    assert!(!service.exists());
    assert_eq!(f.task()["stage"], "scheduled");
}

fn daily(scenario: &str) -> Fixture {
    let f = Fixture::new("review");
    f.scenario(scenario);
    let cfg = json!({"local_peer":"local","idle_minutes":30,
        "daily":{"utc_offset_minutes":0,"reminder_hour":0,"inbox_session":"f".repeat(32),
            "extra_peers":if scenario=="daily_partial" {vec!["offline"]} else {vec![]}}});
    atomic_write(
        &f.0.path().join(".config/kite/proactive.json"),
        cfg.to_string().as_bytes(),
        0o600,
    )
    .unwrap();
    let harvest = kite_setup::outline::AutoDreamConfig {
        peers: vec!["acp:other".into()],
        include_local: false,
        ..Default::default()
    };
    atomic_write(
        &f.0.path().join(".config/kite/auto-dream.json"),
        &serde_json::to_vec(&harvest).unwrap(),
        0o600,
    )
    .unwrap();
    f
}

#[test]
fn unavailable_peer_does_not_discard_other_sessions_or_hide_child_findings() {
    let f = daily("daily_partial");
    let report = f.tick();
    assert_eq!(report["summary"]["sessions"], 2, "{report}");
    assert_eq!(report["summary"]["changes"], 1);
    assert_eq!(report["summary"]["missed_peers"], json!(["acp:offline"]));
    let doc: Value =
        serde_json::from_slice(&fs::read(f.0.path().join("board.json")).unwrap()).unwrap();
    assert!(doc["text"].as_str().unwrap().contains("acp:offline"));
    assert!(f.task().is_null());
}

#[test]
fn global_tracking_without_execution_updates_one_document_and_notifies_once() {
    let f = daily("daily");
    let doc_path = f.0.path().join("board.json");
    let read_doc = || serde_json::from_slice::<Value>(&fs::read(&doc_path).unwrap()).unwrap();
    f.ok(&["proactive", "tick", "--dry-run"]);
    assert!(!doc_path.exists());
    let report = f.tick();
    assert_eq!(report["summary"]["sessions"], 1, "{report}");
    assert_eq!(report["summary"]["changes"], 1, "{report}");
    assert_eq!(f.ok(&["proactive", "status"])["execution_enabled"], false);
    assert_eq!(report["sync"], "published", "{report}");
    assert_eq!(report["reminder"], "inbox_queued");
    assert!(
        !f.0.path()
            .join(".local/state/kite/auto-dream/daily-brief.md")
            .exists()
    );
    assert!(f.task().is_null());
    let mut doc = read_doc();
    let text = doc["text"].as_str().unwrap();
    assert!(
        text.contains("1 项未结")
            && text.contains("导入时缺少邮箱字段")
            && text.contains("[org/app#19](https://github.com/org/app/pull/19)")
    );
    doc["text"] = json!(format!("{text}\n\n用户保留的备注"));
    fs::write(&doc_path, doc.to_string()).unwrap();
    let notice =
        f.0.path()
            .join(".local/state/kite/node/proactive-reminder.json");
    f.ok(&["proactive", "tick", "--dry-run"]);
    assert!(notice.exists());
    let first = f.tick();
    assert_eq!(first["sync"], "unchanged");
    assert_eq!(first["reminder"], "not_due");
    assert_eq!(first["summary"], "not_due");
    assert_eq!(
        fs::metadata(notice).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(f.tick()["reminder"], "not_due");
    assert_eq!(f.ok(&["proactive", "close", "1"])["sync"], "published");
    let updated = read_doc();
    let text = updated["text"].as_str().unwrap();
    assert!(
        text.contains("0 项未结") && text.contains("用户保留的备注") && text.contains("本轮已处理")
    );
    assert_eq!(updated["id"], doc["id"]);
    assert_eq!(f.ok(&["proactive", "sync"])["sync"], "unchanged");
}

#[test]
fn outage_or_conflict_preserves_the_local_delta_and_never_overwrites_user_content() {
    let f = daily("daily_sync_error");
    let report = f.tick();
    assert_eq!(report["summary"]["changes"], 1, "{report}");
    assert_eq!(report["sync"], "sync_failed");
    assert_eq!(f.tick()["sync"], "retry_pending");
    f.scenario("daily");
    assert_eq!(f.ok(&["proactive", "sync"])["sync"], "published");
    let path = f.0.path().join("board.json");
    let mut doc: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    doc["text"] = json!(
        doc["text"]
            .as_str()
            .unwrap()
            .replace("导入时缺少邮箱字段", "用户编辑")
    );
    fs::write(&path, doc.to_string()).unwrap();
    assert_eq!(
        f.ok(&["proactive", "close", "1"])["sync"],
        "document_or_config_conflict"
    );
    assert_eq!(fs::read_to_string(&path).unwrap(), doc.to_string());
    assert_eq!(
        f.ok(&["proactive", "status"])["board"]["recap"][0]["status"],
        "done"
    );
    let invalid = daily("daily_invalid");
    assert_eq!(invalid.tick()["summary"]["changes"], 0);
    assert_eq!(
        invalid.ok(&["proactive", "status"])["board"]["items"],
        json!([])
    );
    assert_eq!(invalid.tick()["reminder"], "empty");
}

#[test]
fn today_captures_ticketless_work_without_consuming_the_daily_review() {
    let f = daily("daily_today");
    let preview = f.ok(&["proactive", "today", "--preview"]);
    assert_eq!(preview["proposed"][0]["status"], "verifying", "{preview}");
    assert!(!f.0.path().join("board.json").exists());
    let today = f.ok(&["proactive", "today"]);
    assert_eq!(today["changes"], 1, "{today}");
    assert_eq!(today["reminder"], "inbox_queued");
    let status = f.ok(&["proactive", "status"]);
    assert_eq!(status["execution_enabled"], false);
    assert!(status["board"]["summarized_date"].is_null());
    assert_eq!(status["board"]["items"][0]["ticket"], "");
    let doc: Value =
        serde_json::from_slice(&fs::read(f.0.path().join("board.json")).unwrap()).unwrap();
    let page = doc["text"].as_str().unwrap();
    assert!(page.contains("导入缺少邮箱字段") && page.contains("待复验"));
    let again = f.ok(&["proactive", "today"]);
    assert_eq!(again["reminder"], "not_due");
    assert_eq!(again["changes"], 0);
    assert!(f.task().is_null());
}

#[test]
fn next_day_reconciles_all_open_rows_and_quiet_day_keeps_only_unfinished_work() {
    let f = daily("daily_seed");
    let home = f.0.path();
    let schedule = home.join(".local/state/kite/auto-dream/schedule.json");
    let read = |path: &std::path::Path| -> Value {
        serde_json::from_slice(&fs::read(path).unwrap()).unwrap()
    };
    // Move only the isolated fixture's calendar checkpoints. Each invocation
    // starts a new CLI process and uses the same saved board and fake Outline.
    let advance = || {
        let mut state = read(&schedule);
        state["board"]["summarized_date"] = json!("2020-01-01");
        state["board"]["last_reminder_day"] = json!(1);
        atomic_write(&schedule, &serde_json::to_vec(&state).unwrap(), 0o600).unwrap();
    };
    let notice = home.join(".local/state/kite/node/proactive-reminder.json");
    let page = home.join("board.json");
    assert_eq!(f.tick()["summary"]["added"], 2);
    let first = read(&notice);
    let first = first["title"].as_str().unwrap();
    assert!(first.contains("导入时缺少邮箱字段") && first.contains("导出重试未验证"));
    advance();
    f.scenario("daily_roll");
    let report = f.tick();
    assert_eq!(report["summary"]["previous"], 2, "{report}");
    assert_eq!(report["summary"]["closed"], 1);
    assert_eq!(report["summary"]["carried"], 1);
    assert_eq!(report["reminder"], "inbox_queued");
    let content = read(&page);
    let text = content["text"].as_str().unwrap();
    assert_eq!(text.matches("导入时缺少邮箱字段").count(), 1);
    assert!(!text.contains("补测空邮箱的导入结果"));
    assert!(text.contains("本轮已处理") && text.contains("导出重试未验证"));
    assert!(
        read(&notice)["title"]
            .as_str()
            .unwrap()
            .contains("本轮完成 1 项")
    );
    assert_eq!(f.tick()["reminder"], "not_due");
    assert_eq!(read(&page), content);
    advance();
    f.scenario("daily_quiet");
    let report = f.tick();
    assert_eq!(report["summary"]["sessions"], 0, "{report}");
    assert_eq!(report["summary"]["previous"], 1);
    assert_eq!(report["summary"]["carried"], 1);
    assert_eq!(report["reminder"], "inbox_queued");
    let content = read(&page);
    let text = content["text"].as_str().unwrap();
    assert!(!text.contains("导入时缺少邮箱字段") && !text.contains("本轮已处理"));
    assert!(text.contains("导出重试未验证"));
    let notice = read(&notice);
    let title = notice["title"].as_str().unwrap();
    assert!(title.contains("导出重试未验证") && !title.contains("本轮完成"));
    let visible = f.ok(&["proactive", "status"]);
    assert_eq!(visible["board"]["items"][0]["id"], 2);
    assert_eq!(visible["board"]["recap"], json!([]));
    assert!(visible["board"].get("history").is_none());
    assert!(f.task().is_null());
}

#[test]
fn daily_harvest_preserves_antigravity_uniform_mtime_turns_and_writes_todo_context_cache() {
    let f = daily("daily_uniform_mtime");
    let report = f.tick();
    assert_eq!(report["summary"]["sessions"], 1, "{report}");
    assert_eq!(report["summary"]["changes"], 1, "{report}");
    assert_eq!(report["sync"], "published", "{report}");

    let cache_path = f.0.path().join(".cache/kite/todo-context.json");
    assert!(cache_path.is_file());
    assert_eq!(
        fs::metadata(&cache_path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let snap: Value = serde_json::from_slice(&fs::read(&cache_path).unwrap()).unwrap();
    assert_eq!(snap["version"], 1);
    assert_eq!(snap["execution_enabled"], false);
    assert_eq!(snap["features"].as_array().unwrap().len(), 1);
    let feat = &snap["features"][0];
    assert_eq!(feat["delivery_status"], "partially_done");
    assert_eq!(
        feat["decisions"],
        json!(["边界热修暂不单独拆 PR，优先推进联调测试"])
    );
    assert_eq!(
        feat["active_owners"][0]["session_id"],
        "11111111222222223333333344444444"
    );
    assert_eq!(feat["settled_milestones"].as_array().unwrap().len(), 1);
    assert_eq!(feat["remaining_gaps"].as_array().unwrap().len(), 1);

    // Local context cache MUST also update immediately on `close` even if Outline sync fails.
    f.scenario("daily_sync_error");
    let closed = f.ok(&["proactive", "close", "1"]);
    assert_eq!(closed["sync"], "sync_failed");
    let snap_after: Value = serde_json::from_slice(&fs::read(&cache_path).unwrap()).unwrap();
    assert_eq!(snap_after["features"][0]["delivery_status"], "done");
    assert!(
        snap_after["features"][0]
            .get("remaining_gaps")
            .and_then(Value::as_array)
            .is_none_or(Vec::is_empty)
    );
}

#[test]
fn max_capacity_rust_projection_write_revision_refresh_and_provider_convergence() {
    use kite_proactive::{
        Schedule, Source,
        todos::{
            ActiveOwner, DeliveryStage, Item, MAX_CONTEXT_SNAPSHOT_BYTES, Milestone, Status,
            Tracking,
        },
    };
    use std::path::Path;

    let f = daily("daily_quiet");
    let home = f.0.path();
    let inbox_id = "f".repeat(32);
    let base_ts: i64 = 1_798_600_000;

    let mut schedule = Schedule::default();
    for i in 1..=128u64 {
        let milestones = (1..=16u64)
            .map(|m| Milestone {
                key: format!("ms:{i}:{m:016x}"),
                summary: format!("M-{i:03}-{m:02} 阶段验证已完成并归档追溯记录"),
                completed_at: base_ts + (i as i64) * 20 + (m as i64),
            })
            .collect();
        schedule.board.items.push(Item {
            id: i,
            source: Source {
                key: format!("session:local:codex:item-{i:03}"),
                project: "billing-api".into(),
                revision: base_ts.to_string(),
                outline_id: None,
            },
            ticket: format!("org/billing-api#{i}"),
            title: format!("功能{i:03}主线收尾"),
            next: format!("核对功能{i:03}最终预发表现"),
            status: Status::Verifying,
            due: None,
            updated: base_ts + 5_000 + (i as i64),
            tracking: Some(Tracking {
                session: format!("session:local:codex:origin-{i:03}"),
                list: "发布清单".into(),
                group: format!("功能组{i:03}"),
                acceptance: format!("功能组{i:03}全部缺口验收通过"),
            }),
            stage: Some(DeliveryStage::BaselineShipped),
            verified_history: vec![],
            active_owner: Some(ActiveOwner {
                peer: "local".into(),
                session_id: format!("{i:032x}"),
                label: None,
                state: Some("working".into()),
                updated_at: base_ts + 5_000 + (i as i64),
            }),
            decisions: vec![],
            milestones,
        });
    }
    atomic_write(
        &home.join(".local/state/kite/auto-dream/schedule.json"),
        &serde_json::to_vec_pretty(&schedule).unwrap(),
        0o600,
    )
    .unwrap();

    // 1. Real Rust `kite-setup proactive sync` writes compact >512 KiB cache atomically.
    let sync1 = f.ok(&["proactive", "sync"]);
    assert_eq!(sync1["open"], 128, "{sync1}");
    let cache_path = home.join(".cache/kite/todo-context.json");
    assert!(cache_path.is_file());
    assert_eq!(
        fs::metadata(&cache_path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let bytes1 = fs::read(&cache_path).unwrap();
    assert!(
        bytes1.len() > 512 * 1024,
        "expected Rust compact cache ({} bytes) to exceed legacy 512 KiB limit",
        bytes1.len()
    );
    assert!(
        bytes1.len() <= MAX_CONTEXT_SNAPSHOT_BYTES,
        "Rust cache ({} bytes) exceeded shared {} byte contract",
        bytes1.len(),
        MAX_CONTEXT_SNAPSHOT_BYTES
    );
    let snap1: Value = serde_json::from_slice(&bytes1).unwrap();
    let rev1 = snap1["revision"].as_str().unwrap().to_owned();
    assert_eq!(snap1["features"].as_array().unwrap().len(), 128);
    assert_eq!(snap1["recap"].as_array().unwrap().len(), 128 * 16);
    let snap1_path = home.join("snap-rev1.json");
    fs::write(&snap1_path, &bytes1).unwrap();

    // 2. Real Rust `kite-setup proactive close 1` refreshes the >512 KiB cache with a new revision.
    let closed = f.ok(&["proactive", "close", "1"]);
    assert_eq!(closed["open"], 127, "{closed}");
    let bytes2 = fs::read(&cache_path).unwrap();
    assert!(bytes2.len() > 512 * 1024);
    assert!(bytes2.len() <= MAX_CONTEXT_SNAPSHOT_BYTES);
    let snap2: Value = serde_json::from_slice(&bytes2).unwrap();
    let rev2 = snap2["revision"].as_str().unwrap().to_owned();
    assert_ne!(rev1, rev2, "closing an item must advance snapshot revision");
    let snap2_path = home.join("snap-rev2.json");
    fs::write(&snap2_path, &bytes2).unwrap();

    // 3. Real TypeScript `@kite/providers` consumer reads the exact Rust-written files from disk,
    //    persists `-todo-ctx.json` every turn, delivers all 2,048 milestones exactly once, then
    //    processes the rev1 -> rev2 closure without repeating any earlier milestone.
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap();
    let bun = std::env::var("KITE_BUN").unwrap_or_else(|_| "bun".into());
    let acp_state_dir = home.join("acp-state");
    fs::create_dir_all(&acp_state_dir).unwrap();
    let script = r#"
import { readTodoContextState, writeTodoContextState } from "./packages/providers/src/acp-state.ts";
import {
  createInitialTodoSessionState,
  readTodoContextSnapshot,
  renderTodoContext,
  renderTodoRefreshBlock,
} from "./packages/providers/src/kite-context.ts";

const snap1Path = process.env.SNAP1_PATH;
const snap2Path = process.env.SNAP2_PATH;
const stateDir = process.env.STATE_DIR;
const inboxId = process.env.INBOX_ID;
if (!snap1Path || !snap2Path || !stateDir || !inboxId) throw new Error("missing test env");
const record = { id: inboxId };

const s1 = readTodoContextSnapshot({ env: { KITE_TODO_CONTEXT_PATH: snap1Path } });
if (!s1) throw new Error("failed to read rev1 Rust snapshot from disk");
if (s1.features.length !== 128 || (s1.recap?.length ?? 0) !== 2048) {
  throw new Error(`unexpected rev1 shape: features=${s1.features.length} recap=${s1.recap?.length}`);
}

const init = renderTodoContext({
  cwd: "/repo/billing-api",
  sessionId: inboxId,
  env: { KITE_TODO_CONTEXT_PATH: snap1Path },
  nowSecs: s1.as_of,
});
if (!init || init.mode !== "coordinator" || init.selectedFeatureIds.length !== 128) {
  throw new Error("initial coordinator render failed");
}
const initState = createInitialTodoSessionState(init, s1.as_of);
writeTodoContextState(record, initState, stateDir);
if (JSON.stringify(readTodoContextState(record, stateDir)) !== JSON.stringify(initState)) {
  throw new Error("initial persisted state mutated on reload");
}

const seen = new Map();
for (const m of init.rendered.matchAll(/M-(\d{3})-(\d{2})/g)) {
  seen.set(m[0], (seen.get(m[0]) ?? 0) + 1);
}

let turns = 0;
while (turns < 350) {
  const prev = readTodoContextState(record, stateDir);
  const step = renderTodoRefreshBlock(
    {
      cwd: "/repo/billing-api",
      sessionId: inboxId,
      env: { KITE_TODO_CONTEXT_PATH: snap1Path },
      nowSecs: s1.as_of + 1 + turns,
    },
    prev,
    false,
  );
  if (!step) break;
  turns++;
  if (step.block.includes("<kite-todo-context")) {
    throw new Error(`unexpected full context re-emit on turn ${turns}`);
  }
  for (const m of step.block.matchAll(/M-(\d{3})-(\d{2})/g)) {
    seen.set(m[0], (seen.get(m[0]) ?? 0) + 1);
  }
  writeTodoContextState(record, step.nextState, stateDir);
  if (JSON.stringify(readTodoContextState(record, stateDir)) !== JSON.stringify(step.nextState)) {
    throw new Error(`persisted state drifted on turn ${turns}`);
  }
}
if (seen.size !== 2048) throw new Error(`expected 2048 milestones, got ${seen.size} in ${turns} turns`);
for (const [label, count] of seen) {
  if (count !== 1) throw new Error(`milestone ${label} emitted ${count} times`);
}
const settled1 = renderTodoRefreshBlock(
  {
    cwd: "/repo/billing-api",
    sessionId: inboxId,
    env: { KITE_TODO_CONTEXT_PATH: snap1Path },
    nowSecs: s1.as_of + 500,
  },
  readTodoContextState(record, stateDir),
  false,
);
if (settled1 !== null) throw new Error("rev1 failed to converge to null");

// Switch to rev2 written by `kite-setup proactive close 1`: must deliver closure without repeats.
const s2 = readTodoContextSnapshot({ env: { KITE_TODO_CONTEXT_PATH: snap2Path } });
if (!s2 || s2.revision === s1.revision) throw new Error("expected distinct rev2 snapshot");
const stepRev2 = renderTodoRefreshBlock(
  {
    cwd: "/repo/billing-api",
    sessionId: inboxId,
    env: { KITE_TODO_CONTEXT_PATH: snap2Path },
    nowSecs: s2.as_of + 1,
  },
  readTodoContextState(record, stateDir),
  false,
);
if (!stepRev2 || !stepRev2.block.includes("done") || !stepRev2.block.includes("功能001主线收尾")) {
  throw new Error(`rev2 closure delta missing expected item-1 done notice: ${stepRev2?.block}`);
}
for (const m of stepRev2.block.matchAll(/M-(\d{3})-(\d{2})/g)) {
  throw new Error(`rev2 re-emitted previously announced milestone ${m[0]}`);
}
writeTodoContextState(record, stepRev2.nextState, stateDir);
const settled2 = renderTodoRefreshBlock(
  {
    cwd: "/repo/billing-api",
    sessionId: inboxId,
    env: { KITE_TODO_CONTEXT_PATH: snap2Path },
    nowSecs: s2.as_of + 2,
  },
  readTodoContextState(record, stateDir),
  false,
);
if (settled2 !== null) throw new Error(`rev2 failed to converge to null: ${settled2.block}`);
console.log(JSON.stringify({ ok: true, turns, milestones: seen.size, rev1: s1.revision, rev2: s2.revision }));
"#;
    let out = Command::new(&bun)
        .current_dir(repo_root)
        .env("SNAP1_PATH", &snap1_path)
        .env("SNAP2_PATH", &snap2_path)
        .env("STATE_DIR", &acp_state_dir)
        .env("INBOX_ID", &inbox_id)
        .args(["-e", script])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "Provider Bun verification failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );

    // 4. Cache write failure MUST surface loudly instead of silently preserving stale cache.
    let bad_target = home.join("cache-is-a-directory");
    fs::create_dir_all(&bad_target).unwrap();
    let failed = Command::new(std::env::var_os("CARGO_BIN_EXE_kite-setup").unwrap())
        .env_clear()
        .env("HOME", home)
        .env(
            "PATH",
            format!("{}/.local/bin:/usr/bin:/bin", home.display()),
        )
        .env("OUTLINE_URL", "https://outline.invalid")
        .env("OUTLINE_API_KEY", "test")
        .env("KITE_TODO_CONTEXT_PATH", &bad_target)
        .current_dir(home)
        .args(["proactive", "sync"])
        .output()
        .unwrap();
    assert!(
        !failed.status.success(),
        "expected proactive sync to fail when todo-context.json cannot be written, got stdout={}",
        String::from_utf8_lossy(&failed.stdout)
    );
}

#[test]
fn cache_write_failure_surfaces_without_blocking_outline_sync_or_daily_reminder() {
    let f = daily("daily_uniform_mtime");
    let home = f.0.path();
    let bad_target = home.join("cache-is-a-directory");
    fs::create_dir_all(&bad_target).unwrap();
    let page = home.join("board.json");
    let notice = home.join(".local/state/kite/node/proactive-reminder.json");

    let run_with_cache = |args: &[&str], cache_target: &std::path::Path| {
        Command::new(std::env::var_os("CARGO_BIN_EXE_kite-setup").unwrap())
            .env_clear()
            .env("HOME", home)
            .env(
                "PATH",
                format!("{}/.local/bin:/usr/bin:/bin", home.display()),
            )
            .env("OUTLINE_URL", "https://outline.invalid")
            .env("OUTLINE_API_KEY", "test")
            .env("KITE_TODO_CONTEXT_PATH", cache_target)
            .current_dir(home)
            .args(args)
            .output()
            .unwrap()
    };

    // 1. Tick with unwritable cache MUST still publish Outline and queue the daily reminder,
    //    while surfacing the cache write error as a non-zero exit.
    let tick1 = run_with_cache(&["proactive", "tick"], &bad_target);
    assert!(
        !tick1.status.success(),
        "expected non-zero exit when context cache is unwritable"
    );
    assert!(
        !String::from_utf8_lossy(&tick1.stderr).trim().is_empty(),
        "expected visible stderr message for cache write failure"
    );
    assert!(page.is_file(), "Outline document must still be published");
    let page_v1: Value = serde_json::from_slice(&fs::read(&page).unwrap()).unwrap();
    assert!(
        page_v1["text"]
            .as_str()
            .unwrap()
            .contains("编辑器联验与边界项裁决")
    );
    assert!(
        notice.is_file(),
        "daily inbox reminder must still be queued"
    );
    let first_notice = fs::read(&notice).unwrap();
    assert!(!first_notice.is_empty());

    // 2. Second tick on the same calendar day with cache still unwritable MUST deduplicate the
    //    reminder (not re-creating the removed notice file) while still surfacing cache failure.
    fs::remove_file(&notice).unwrap();
    f.scenario("daily_quiet");
    let tick2 = run_with_cache(&["proactive", "tick"], &bad_target);
    assert!(!tick2.status.success());
    assert!(
        !notice.exists(),
        "daily reminder must remain deduplicated by calendar day even when cache writes fail"
    );

    // 3. `close 1` with unwritable cache MUST still update and publish the Outline document
    //    while surfacing the cache failure.
    let close_out = run_with_cache(&["proactive", "close", "1"], &bad_target);
    assert!(!close_out.status.success());
    let page_v2: Value = serde_json::from_slice(&fs::read(&page).unwrap()).unwrap();
    assert_ne!(page_v1["text"], page_v2["text"]);
    assert!(page_v2["text"].as_str().unwrap().contains("本轮已处理"));

    // 4. Once cache path is writable again, `proactive tick` succeeds cleanly and writes the cache.
    let good_target = home.join(".cache/kite/todo-context.json");
    let tick3 = run_with_cache(&["proactive", "tick"], &good_target);
    assert!(
        tick3.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&tick3.stderr)
    );
    let report3: Value = serde_json::from_slice(&tick3.stdout).unwrap();
    assert_eq!(report3["sync"], "unchanged");
    assert_eq!(report3["reminder"], "not_due");
    assert!(good_target.is_file());
    let snap: Value = serde_json::from_slice(&fs::read(&good_target).unwrap()).unwrap();
    assert_eq!(snap["features"][0]["delivery_status"], "done");

    // 5. `proactive today` with unwritable cache MUST also still publish Outline and queue reminder.
    let ft = daily("daily_today");
    let thome = ft.0.path();
    let tbad = thome.join("today-cache-dir");
    fs::create_dir_all(&tbad).unwrap();
    let today_out = Command::new(std::env::var_os("CARGO_BIN_EXE_kite-setup").unwrap())
        .env_clear()
        .env("HOME", thome)
        .env(
            "PATH",
            format!("{}/.local/bin:/usr/bin:/bin", thome.display()),
        )
        .env("OUTLINE_URL", "https://outline.invalid")
        .env("OUTLINE_API_KEY", "test")
        .env("KITE_TODO_CONTEXT_PATH", &tbad)
        .current_dir(thome)
        .args(["proactive", "today"])
        .output()
        .unwrap();
    assert!(!today_out.status.success());
    assert!(thome.join("board.json").is_file());
    assert!(
        thome
            .join(".local/state/kite/node/proactive-reminder.json")
            .is_file()
    );
}
