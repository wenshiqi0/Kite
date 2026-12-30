use super::*;
use serde_json::json;

const BASE: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const HEAD: &str = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const NOW: i64 = 1_790_000_000;

fn config() -> Config {
    serde_json::from_value(json!({
        "local_peer":"here", "idle_minutes":30,
        "projects":{"app":{"repo_root":"/repo","base_ref":"main","scope":"Fix regressions",
            "check":"cargo test", "finish":"Open a PR"}}
    }))
    .unwrap()
}

fn batch(rev: &str) -> Batch {
    let mut b = Batch::default();
    for key in ["outline:goal", "session:here:codex:id"] {
        b.insert(Source {
            key: key.into(),
            project: "app".into(),
            revision: rev.into(),
            outline_id: key.starts_with("outline:").then(|| "doc".into()),
        });
    }
    b
}

fn output() -> String {
    format!(
        "summary\n{PLAN_MARKER}{}",
        json!([
            {"source":"outline:goal","task":"Implement","verify":"Add tests","delay_minutes":10},
            {"source":"session:here:codex:id","task":"Fix","verify":"Run tests","delay_minutes":0},
        ])
    )
}

fn seeded(c: &Config) -> Schedule {
    let mut s = Schedule::default();
    let b = batch("1");
    assert!(b.new_goals(&s));
    assert_eq!(b.accept(&b, &mut s, c, b.parse(&output()).unwrap(), NOW), 2);
    assert!(!b.new_goals(&s));
    s
}

#[test]
fn config_defaults_to_review_and_rejects_missing_bounds() {
    let mut cfg = config();
    cfg.validate().unwrap();
    assert_eq!(cfg.projects["app"].mode, Mode::Review);
    cfg.projects.get_mut("app").unwrap().repo_root = "relative".into();
    assert!(cfg.validate().is_err());
    cfg = config();
    cfg.idle_minutes = 0;
    assert!(cfg.validate().is_err());
    cfg = config();
    cfg.projects.clear();
    assert!(cfg.validate().is_err());
}

#[test]
fn never_infer_permission_or_target_from_model_text() {
    let b = batch("1");
    assert!(b.parse(&format!("{PLAN_MARKER}[]")).unwrap().is_empty());
    for bad in [
        "unstructured report".into(),
        format!("{}\nmore", output()),
        output().replace("outline:goal", "outline:injected"),
        output().replace("outline:goal", "session:here:codex:id"),
        output().replace("\"task\":", "\"mode\":\"auto\",\"task\":"),
        output().replace("\"task\":", "\"cwd\":\"/tmp\",\"task\":"),
        output().replace("\"delay_minutes\":10", "\"delay_minutes\":1441"),
        output().replace("Implement", "a\\nb"),
    ] {
        assert!(b.parse(&bad).is_err(), "{bad}");
    }
}

#[test]
fn deduplicates_across_restarts_and_rechecks_sources_after_sync() {
    let cfg = config();
    let b = batch("1");
    let mut s: Schedule =
        serde_json::from_slice(&serde_json::to_vec(&seeded(&cfg)).unwrap()).unwrap();
    assert_eq!(
        b.accept(&b, &mut s, &cfg, b.parse(&output()).unwrap(), NOW),
        0
    );
    let different = batch("2");
    assert!(different.new_goals(&s));
    assert_eq!(
        b.accept(&different, &mut s, &cfg, b.parse(&output()).unwrap(), NOW),
        0
    );
    assert!(s.tasks.iter().all(|t| t.stage == Stage::Superseded));
    assert!(different.new_goals(&s));
    assert_eq!(
        different.accept(
            &different,
            &mut s,
            &cfg,
            different.parse(&output()).unwrap(),
            NOW
        ),
        2
    );
    // Incremental batches do not include every older session.
    let empty = Batch::default();
    empty.accept(&empty, &mut s, &cfg, vec![], NOW);
    assert_eq!(s.tasks[2].stage, Stage::Superseded);
    assert_eq!(s.tasks[3].stage, Stage::Scheduled);
}

#[test]
fn defers_until_both_due_and_quiet_observes_despite_user_return() {
    let cfg = config();
    let mut s = seeded(&cfg);
    assert_eq!(s.next(NOW, &cfg, Activity::Busy), Action::Busy);
    assert_eq!(s.next(NOW, &cfg, Activity::Unknown), Action::Unknown);
    assert_eq!(
        s.next(NOW, &cfg, Activity::QuietSince(NOW - 10)),
        Action::WaitUntil(NOW + 1790)
    );
    let quiet = Activity::QuietSince(NOW - 1800);
    s.last_request_batch_update = NOW - 20;
    assert_eq!(s.next(NOW, &cfg, quiet), Action::WaitUntil(NOW + 1780));
    s.last_request_batch_update = NOW - 1800;
    assert_eq!(s.next(NOW, &cfg, quiet), Action::Prepare(1));
    s.tasks[1].stage = Stage::Preparing;
    assert_eq!(s.next(NOW + 600, &cfg, Activity::Busy), Action::Observe(1));
    s.tasks[1].stage = Stage::Starting;
    assert_eq!(s.next(NOW + 600, &cfg, quiet), Action::Attention);
    s.tasks[1].stage = Stage::SendingFinish;
    assert_eq!(s.next(NOW + 600, &cfg, quiet), Action::Attention);
    let id = s.tasks[1].id.clone();
    s.decide(&id, None).unwrap();
    assert_eq!(s.next(NOW, &cfg, quiet), Action::WaitUntil(NOW + 600));
    assert_eq!(s.next(NOW + 600, &cfg, quiet), Action::Prepare(0));
}

#[test]
fn approval_is_single_use_bound_to_revision_and_original_authorization() {
    let mut cfg = config();
    let mut s = seeded(&cfg);
    let id = s.tasks[0].id.clone();
    s.tasks[0].stage = Stage::Preparing;
    s.tasks[0].base_sha = Some(BASE.into());
    assert!(s.decide(&id, Some(HEAD)).is_err());
    s.tasks[0].prepared(HEAD);
    assert_eq!(s.tasks[0].stage, Stage::AwaitingApproval);
    assert!(s.decide(&id, Some(BASE)).is_err());
    s.decide(&id, Some(HEAD)).unwrap();
    assert!(s.decide(&id, Some(HEAD)).is_err());
    assert_eq!(
        s.next(NOW, &cfg, Activity::QuietSince(0)),
        Action::Finish(0)
    );
    cfg.projects.get_mut("app").unwrap().mode = Mode::Auto;
    assert_eq!(
        s.next(NOW, &cfg, Activity::QuietSince(0)),
        Action::Attention
    );
}

#[test]
fn auto_requires_a_new_commit_and_rechecks_idle_before_finishing() {
    let mut cfg = config();
    cfg.projects.get_mut("app").unwrap().mode = Mode::Auto;
    let mut s = seeded(&cfg);
    for t in &mut s.tasks {
        t.stage = Stage::Preparing;
        t.base_sha = Some(BASE.into());
    }
    s.tasks[0].prepared(BASE);
    assert_eq!(s.tasks[0].stage, Stage::Blocked);
    s.tasks[1].prepared(HEAD);
    assert_eq!(s.tasks[1].stage, Stage::Ready);
    assert_eq!(s.next(NOW, &cfg, Activity::Busy), Action::Busy);
    assert_eq!(
        s.next(NOW, &cfg, Activity::QuietSince(0)),
        Action::Finish(1)
    );
}

#[test]
fn global_rows_follow_evidence_across_sessions_without_granting_permissions() {
    use todos::{Board, MARKER, Status};
    let mut cfg = config();
    cfg.projects.clear();
    cfg.daily = Some(todos::Daily {
        extra_peers: vec![],
        start_date: None,
        utc_offset_minutes: 480,
        reminder_hour: Some(9),
        inbox_session: None,
    });
    cfg.validate().unwrap();
    let mut board = Board::default();
    let sources = ["a", "b", "foreign"]
        .into_iter()
        .map(|key| {
            let project = if key == "foreign" { "other" } else { "app" };
            (
                key.to_string(),
                todos::Evidence {
                    source: Source {
                        key: key.into(),
                        project: project.into(),
                        revision: "100".into(),
                        outline_id: None,
                    },
                    digest: format!(
                        "{project}#57 待核对导入字段冲突。{project}#58 需要检查重复提交。"
                    ),
                },
            )
        })
        .collect();
    let update = |id: Option<u64>, source: &str, status: &str| {
        format!(
            "summary\n{MARKER}{}\n{PLAN_MARKER}[]",
            json!([{
                "id":id,"source":source,"ticket":"app#57","quote":"待核对导入字段冲突","title":"导入字段冲突","next":"核对缺失的字段","status":status,"due":"2028-02-29"
            }])
        )
    };
    let first = update(None, "a", "open");
    board.reconcile(&first, &sources, NOW).unwrap();
    board.reconcile(&first, &sources, NOW + 1).unwrap();
    board
        .reconcile(&format!("{MARKER}[]"), &sources, NOW + 2)
        .unwrap();
    assert_eq!(board.items.len(), 1);
    assert_eq!(board.items[0].updated, NOW);
    for bad in [
        update(Some(2), "a", "done"),
        first.replace("核对缺失的字段", "ghp_test"),
        first.replace("核对缺失的字段", "/home/foo"),
        first.replace("2028-", "2027-"),
        first.replace("核对缺失的字段", "a\\nb"),
        format!("{first}\n{first}"),
    ] {
        assert!(board.reconcile(&bad, &sources, NOW + 3).is_err(), "{bad}");
        assert_eq!(board.last_analysis, Some(NOW + 2));
        assert_eq!(board.items[0].status, Status::Open);
    }
    let mut blocked = Board::default();
    for unsupported in [
        update(Some(1), "foreign", "cancelled"),
        update(Some(1), "unknown", "done"),
        first.replace("app#57", "app#5"),
        first.replace("app#57", "app#900"),
        first.replace("待核对导入字段冲突", "凭空猜测有未完成的工作"),
        first.replace("app#57", "https://untrusted.test/org/app/issues/57"),
        first.replace("导入字段冲突", "跟进"),
        first.replace("\"id\":", "\"mode\":\"auto\",\"id\":"),
    ] {
        assert_eq!(blocked.reconcile(&unsupported, &sources, NOW).unwrap(), 0);
        assert_eq!(blocked.open().count(), 0);
    }
    board
        .reconcile(&update(Some(1), "b", "done"), &sources, NOW + 4)
        .unwrap();
    assert_eq!(board.open().count(), 0);
    assert!(board.items.is_empty());
    assert_eq!(board.recap[0].source.key, "b");
    board.reconcile(&first, &sources, NOW + 5).unwrap();
    assert_eq!(board.open().count(), 0);
    assert!(board.recap.is_empty());
    assert_eq!(board.previous_outcome(1).unwrap().source.key, "b");
}

#[test]
fn daily_window_uses_local_date_and_skips_already_reminded_days() {
    let mut cfg = todos::Daily {
        extra_peers: vec![],
        start_date: None,
        utc_offset_minutes: 480,
        reminder_hour: Some(9),
        inbox_session: None,
    };
    assert_eq!(cfg.reminder_day(3599, None), None);
    assert_eq!(cfg.reminder_day(3600, None), Some(0));
    assert_eq!(cfg.reminder_day(4000, Some(0)), None);
    assert_eq!(cfg.reminder_day(86400, Some(0)), None);
    assert_eq!(cfg.reminder_day(90000, Some(0)), Some(1));
    cfg.reminder_hour = None;
    assert_eq!(cfg.reminder_day(90000, None), None);
    cfg.reminder_hour = Some(24);
    assert!(!cfg.valid());
}

#[test]
fn one_pr_can_have_two_specific_problems_but_a_rollup_cannot_supply_evidence() {
    use todos::{Board, Evidence, MARKER, ticket_label};
    let link = "https://github.com/team/import/pull/23";
    let unrelated = "https://github.com/team/import/issues/24";
    assert_eq!(ticket_label(link).unwrap(), "team/import#23");
    assert_eq!(ticket_label(unrelated).unwrap(), "team/import#24");
    assert!(ticket_label("#23").is_none());
    assert!(ticket_label("PR #23").is_none());
    let evidence = [(
        "a".to_owned(),
        Evidence {
            source: Source {
                key: "a".into(),
                project: "import".into(),
                revision: "25".into(),
                outline_id: None,
            },
            digest: format!("{link} CSV 导入漏掉邮箱列。重复提交会创建两条记录。"),
        },
    )]
    .into_iter()
    .collect();
    let row = |ticket: &str, quote: &str, title: &str, next: &str| {
        json!({
            "source":"a","ticket":ticket,"quote":quote,"title":title,"next":next,"status":"open"
        })
    };
    let rows = json!([
        row(link, "CSV 导入漏掉邮箱列","导入丢失邮箱列","补测空邮箱和带引号的列"),
        row(link, "重复提交会创建两条记录","重复提交导致重复创建","检查幂等键是否复用"),
        row(unrelated, "重复提交会创建两条记录","没有这个工单","这个不应被添加"),
        row(link, "推进本批 PR","推进本批发布","检查所有进度"),
        {"source":"a","title":"继续跟进本周所有任务","next":"完成全部收尾","status":"open"}
    ]);
    let mut board = Board::default();
    board
        .reconcile(&format!("{MARKER}{rows}"), &evidence, NOW)
        .unwrap();
    assert_eq!(board.open().count(), 2);
    board.close(1, NOW + 1).unwrap();
    assert_eq!(board.open().next().unwrap().title, "重复提交导致重复创建");
}

#[test]
fn reviewed_handoff_is_add_only_and_survives_daily_windows() {
    use todos::{Board, Evidence, Handoff, MARKER};
    let ticket = "https://github.com/org/widgets/pull/12";
    let row = |link: &str| -> Handoff {
        serde_json::from_value(json!({
            "tracking":{"session":"session:acp:home:original","list":"Release","group":"Widget store","acceptance":"Shared staging"},
            "project":"widgets","ticket":link,"title":"商品排序不稳定","next":"复验同价商品顺序",
            "status":"blocked","quote":link
        })).unwrap()
    };
    let mut b = Board::default();
    let proof = format!("assigned {ticket}");
    assert!(
        b.carry(
            vec![row(ticket), row("https://github.com/org/widgets/pull/13")],
            &proof,
            NOW
        )
        .is_err()
    );
    assert!(b.items.is_empty());
    assert_eq!(b.carry(vec![row(ticket)], &proof, NOW).unwrap(), 1);
    assert_eq!(b.carry(vec![row(ticket)], &proof, NOW).unwrap(), 0);
    assert!(b.summarized_date.is_none() && b.last_reminder_day.is_none());
    b.reconcile(&format!("{MARKER}[]"), &Default::default(), NOW + 86400)
        .unwrap();
    assert_eq!(b.items.len(), 1);
    let followup = [(
        "new".into(),
        Evidence {
            source: Source {
                key: "new".into(),
                project: "widgets".into(),
                outline_id: None,
                revision: "101".into(),
            },
            digest: format!("{ticket} 已通过分支测试但还未合入"),
        },
    )]
    .into_iter()
    .collect();
    let change = json!([{"id":1,"title":"同价商品排序复测","next":"核对共享预发版本","quote":"已通过分支测试但还未合入","ticket":ticket,"source":"new","status":"verifying"}]);
    assert_eq!(
        b.reconcile(&format!("{MARKER}{change}"), &followup, NOW + 86401)
            .unwrap(),
        1
    );
    assert_eq!(b.items[0].tracking.as_ref().unwrap().group, "Widget store");
    assert_eq!(b.carry(vec![row(ticket)], &proof, NOW + 86402).unwrap(), 0);
    assert_eq!(b.items[0].title, "同价商品排序复测");
    b.close(1, NOW + 86403).unwrap();
    assert_eq!(b.carry(vec![row(ticket)], &proof, NOW + 86404).unwrap(), 0);
    assert_eq!(b.open().count(), 0);
    assert_eq!(b.recap.len(), 1);
}
