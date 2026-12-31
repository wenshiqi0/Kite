//! Read-only inspection of a recorded descendant, without selecting or resuming it.
use super::*;
use kite_agent::sessions::Record;
use kite_agent::subagents::{
    AssociatedSession, AssociatedTask, Subagent, delegated_status, summarize_workflow,
};
use kite_terminal::api::AgentSession;

#[derive(Clone, Debug)]
pub struct SubagentInspection {
    pub items: Vec<Item>,
    pub has_older: bool,
}

fn resolve_parent(
    workspaces: &[HostConnection],
    hosts: &[Host],
    child_host: usize,
    child_row: usize,
) -> Option<(usize, usize)> {
    let parent = workspaces[child_host].sessions[child_row]
        .delegation
        .as_ref()?
        .parent
        .as_ref()?;
    let exact = workspaces
        .iter()
        .position(|entry| entry.host_id == parent.machine);
    let mut candidates = workspaces.iter().enumerate().filter_map(|(index, entry)| {
        let machine_matches = exact.map_or_else(
            || {
                entry.machine.as_deref() == Some(parent.machine.as_str())
                    || hosts
                        .iter()
                        .any(|host| host.id == entry.host_id && host.host == parent.machine)
            },
            |exact| exact == index,
        );
        if !machine_matches {
            return None;
        }
        let row = entry.sessions.iter().position(|record| {
            record.id == parent.session_id
                && parent
                    .provider
                    .as_ref()
                    .is_none_or(|provider| &record.provider == provider)
        })?;
        Some((index, row))
    });
    let (host, row) = candidates.next()?;
    if candidates.next().is_some() || (host, row) == (child_host, child_row) {
        return None;
    }
    Some((host, row))
}

pub(super) fn descendants(
    workspaces: &[HostConnection],
    hosts: &[Host],
    root_host: &str,
    root_session: &str,
) -> Vec<(String, String)> {
    let Some(start) = workspaces.iter().enumerate().find_map(|(host_idx, entry)| {
        (entry.host_id == root_host).then(|| {
            entry
                .sessions
                .iter()
                .position(|record| record.id == root_session)
                .map(|row| (host_idx, row))
        })?
    }) else {
        return Vec::new();
    };
    let mut visited = BTreeSet::from([start]);
    let mut frontier = vec![start];
    let mut found = Vec::new();
    while !frontier.is_empty() && found.len() < 1024 {
        let mut next = Vec::new();
        for (parent_host, parent_row) in frontier {
            for (child_host, workspace) in workspaces.iter().enumerate() {
                for (child_row, child) in workspace.sessions.iter().enumerate() {
                    if visited.contains(&(child_host, child_row)) {
                        continue;
                    }
                    if resolve_parent(workspaces, hosts, child_host, child_row)
                        == Some((parent_host, parent_row))
                    {
                        visited.insert((child_host, child_row));
                        next.push((child_host, child_row));
                        found.push((workspace.host_id.clone(), child.id.clone()));
                        if found.len() >= 1024 {
                            break;
                        }
                    }
                }
                if found.len() >= 1024 {
                    break;
                }
            }
        }
        frontier = next;
    }
    found.reverse();
    found
}

pub(super) fn associate(workspaces: &mut [HostConnection], hosts: &[Host]) {
    for workspace in workspaces.iter_mut() {
        for record in &mut workspace.sessions {
            record.associated_tasks = record.subagents.iter().cloned().map(Into::into).collect();
            record.delegated_child = record
                .delegation
                .as_ref()
                .is_some_and(|group| group.parent.is_some());
        }
    }
    let mut links = Vec::new();
    for (child_host, workspace) in workspaces.iter().enumerate() {
        for (child_row, child) in workspace.sessions.iter().enumerate() {
            let Some(delegation) = &child.delegation else {
                continue;
            };
            let Some(parent) = &delegation.parent else {
                continue;
            };
            let Some((host, row)) = resolve_parent(workspaces, hosts, child_host, child_row) else {
                continue;
            };
            let mut root = None;
            if workspaces[host].sessions[row].delegated_child {
                let mut cur = (host, row);
                let mut seen = BTreeSet::from([(child_host, child_row), cur]);
                while seen.len() <= 32 {
                    let Some(ancestor) = resolve_parent(workspaces, hosts, cur.0, cur.1) else {
                        break;
                    };
                    if !seen.insert(ancestor) {
                        break;
                    }
                    cur = ancestor;
                    if !workspaces[cur.0].sessions[cur.1].delegated_child {
                        root = Some(cur);
                        break;
                    }
                }
            }
            let connected = workspace.connection == ConnectionPhase::Connected;
            let target = AssociatedSession {
                host_id: workspace.host_id.clone(),
                session_id: child.id.clone(),
                machine: workspace
                    .machine
                    .clone()
                    .or_else(|| {
                        hosts
                            .iter()
                            .find(|h| h.id == workspace.host_id)
                            .map(|h| h.host.clone())
                    })
                    .unwrap_or_else(|| workspace.host_id.clone()),
                provider: child.provider.clone(),
                connected,
            };
            let task = AssociatedTask {
                activity: Subagent {
                    id: format!("delegated/{}/{}", workspace.host_id, child.id),
                    parent_id: parent.session_id.clone(),
                    name: delegation
                        .label
                        .clone()
                        .unwrap_or_else(|| child.title.clone()),
                    task: delegation.role.clone().unwrap_or_default(),
                    status: delegated_status(connected, child.archived, &child.status).into(),
                    updated_ms: child.updated_ms,
                },
                session: Some(target),
                delegation_policy: Some(delegation.policy.as_wire().to_owned()),
                inherited_from_parent: delegation.inherited_from_parent.unwrap_or(false),
                role: delegation.role.clone(),
                label: delegation.label.clone(),
            };
            links.push((host, row, root, task));
        }
    }
    for (host, row, root, task) in links {
        let direct = &mut workspaces[host].sessions[row].associated_tasks;
        if !direct
            .iter()
            .any(|existing| existing.activity.id == task.activity.id)
        {
            direct.push(task.clone());
        }
        if let Some((root_host, root_row)) = root {
            let ancestor = &mut workspaces[root_host].sessions[root_row].associated_tasks;
            if !ancestor
                .iter()
                .any(|existing| existing.activity.id == task.activity.id)
            {
                ancestor.push(task);
            }
        }
    }
    for workspace in workspaces.iter_mut() {
        for record in &mut workspace.sessions {
            record.workflow_summary = summarize_workflow(&record.associated_tasks);
        }
    }
}

fn descendant(record: &Record, id: &str) -> Result<AgentSession, AppError> {
    let unavailable = || AppError::State("subagent unavailable in this conversation".into());
    let reference = record.reference.as_ref().ok_or_else(unavailable)?;
    if record.provider != "codex"
        || reference.agent != "codex"
        || reference.kind != "id"
        || reference.value.is_empty()
    {
        return Err(unavailable());
    }
    let agent = record
        .subagents
        .iter()
        .find(|a| a.id == id)
        .ok_or_else(unavailable)?;
    let mut node = agent;
    let mut seen = BTreeSet::new();
    loop {
        if node.id == reference.value || !seen.insert(&node.id) || seen.len() > 32 {
            return Err(unavailable());
        }
        if node.parent_id == reference.value {
            break;
        }
        node = record
            .subagents
            .iter()
            .find(|a| a.id == node.parent_id)
            .ok_or_else(unavailable)?;
    }
    let mut source = reference.clone();
    source.value = agent.id.clone();
    Ok(source)
}

impl AppCore {
    pub(super) async fn inspect_associated_session(
        self: &Arc<Self>,
        host: String,
        id: String,
    ) -> Result<SubagentInspection, AppError> {
        let core = self.clone();
        dispatch(async move {
            let record = core
                .session_record(&host, &id)
                .ok_or_else(|| AppError::State("associated session unavailable".into()))?;
            let c = core.connection()?;
            if c.host.id != host {
                return Err(AppError::State("workspace changed".into()));
            }
            let reference = record
                .reference
                .as_ref()
                .ok_or_else(|| AppError::State("associated session history unavailable".into()))?;
            let history =
                history::read_with_cwd(&c.ssh, reference, None, record.cwd.as_deref()).await;
            if !history.available {
                return Err(AppError::State(
                    "associated session history unavailable".into(),
                ));
            }
            Ok(SubagentInspection {
                items: history.items.clone(),
                has_older: history.page.as_ref().is_some_and(|p| p.has_older),
            })
        })
        .await
    }

    pub async fn inspect_subagent(
        self: &Arc<Self>,
        host: String,
        parent: String,
        child: String,
    ) -> Result<SubagentInspection, AppError> {
        let core = self.clone();
        dispatch(async move {
            let key = ConversationKey::new(host, parent);
            let c = core.connection()?;
            if c.host.id != key.host {
                return Err(AppError::State("workspace changed".into()));
            }
            let record = core
                .session_record(&key.host, &key.conversation)
                .ok_or_else(|| AppError::State("parent conversation unavailable".into()))?;
            let reference = descendant(&record, &child)?;
            // The existing bounded provider-history reader performs no owner/turn actions.
            let history =
                history::read_with_cwd(&c.ssh, &reference, None, record.cwd.as_deref()).await;
            if !history.available {
                return Err(AppError::State("subagent history unavailable".into()));
            }
            Ok(SubagentInspection {
                items: history.items.clone(),
                has_older: history.page.as_ref().is_some_and(|p| p.has_older),
            })
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kite_agent::subagents::Subagent;
    fn record() -> Record {
        let mut record = Record::draft(
            "parent-session".into(),
            "codex".into(),
            String::new(),
            None,
            0,
        );
        record.reference = Some(AgentSession {
            source: "kite:codex".into(),
            agent: "codex".into(),
            kind: "id".into(),
            value: "parent-thread".into(),
        });
        record.subagents = [("child", "parent-thread"), ("grandchild", "child")]
            .into_iter()
            .map(|(id, parent)| Subagent {
                id: id.into(),
                parent_id: parent.into(),
                name: id.into(),
                task: "inspect".into(),
                status: "done".into(),
                updated_ms: 1,
            })
            .collect();
        record
    }
    #[test]
    fn reads_child_and_grandchild_with_the_original_provider_source() {
        let record = record();
        let before = record.clone();
        for id in ["child", "grandchild"] {
            let reference = descendant(&record, id).unwrap();
            assert_eq!(reference.value, id);
            assert_eq!(reference.source, "kite:codex");
        }
        assert_eq!(record, before);
    }
    #[test]
    fn rejects_other_conversations_missing_ancestry_and_cycles() {
        let mut record = record();
        assert!(descendant(&record, "other-thread").is_err());
        assert!(descendant(&record, "parent-thread").is_err());
        record.subagents[0].parent_id = "another-parent".into();
        assert!(descendant(&record, "grandchild").is_err());
        record.subagents[0].parent_id = "grandchild".into();
        assert!(descendant(&record, "grandchild").is_err());
    }
    #[test]
    fn rejects_missing_sources_and_other_provider_kinds() {
        let mut record = record();
        record.reference.as_mut().unwrap().kind = "path".into();
        assert!(descendant(&record, "child").is_err());
        record.reference.as_mut().unwrap().kind = "id".into();
        record.provider = "claude".into();
        assert!(descendant(&record, "child").is_err());
        record.provider = "codex".into();
        record.reference = None;
        assert!(descendant(&record, "child").is_err());
    }

    #[test]
    fn cross_provider_tasks_join_by_machine_and_keep_offline_facts_out_of_activity() {
        use kite_agent::sessions::{DelegationPolicy, SessionDelegation, SessionParent};

        let parent = record();
        let mut child = Record::draft("remote".into(), "ply".into(), "Remote task".into(), None, 2);
        child.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "real-parent-host".into(),
                session_id: parent.id.clone(),
                provider: Some("codex".into()),
            }),
            spawned_by: None,
            label: Some("Review change".into()),
            role: Some("reviewer".into()),
            policy: DelegationPolicy::HumanInTheLoop,
            worktree_isolated: None,
            write_lock: Some(true),
            inherited_from_parent: Some(true),
        });
        let workspace = |host: &str, machine: &str, record: Record, connection| HostConnection {
            host_id: host.into(),
            machine: Some(machine.into()),
            connection,
            connection_step: ConnectionStep::Idle,
            terminal_backend: TerminalBackendKind::HerdrCore,
            failure: None,
            resources: None,
            sessions: sessions::views(&[record], &[], SessionSort::Newest),
            selected_session: None,
            providers: vec![],
            session_sort: SessionSort::Newest,
        };
        let mut workspaces = [
            workspace(
                "saved-parent",
                "real-parent-host",
                parent,
                ConnectionPhase::Connected,
            ),
            workspace(
                "saved-child",
                "real-child-host",
                child,
                ConnectionPhase::Disconnected,
            ),
        ];
        workspaces[1].sessions[0].status = "working".into();
        associate(&mut workspaces, &[]);
        assert!(workspaces[1].sessions[0].delegated_child);
        let activities = &workspaces[0].sessions[0].associated_tasks;
        assert_eq!(activities.len(), 3);
        assert!(activities[..2].iter().all(|task| task.session.is_none()));
        let task = &activities[2];
        assert_eq!(task.activity.status, "offline");
        assert_eq!(task.activity.name, "Review change");
        assert_eq!(task.delegation_policy.as_deref(), Some("human_in_the_loop"));
        assert!(task.inherited_from_parent);
        assert_eq!(task.role.as_deref(), Some("reviewer"));
        assert_eq!(task.label.as_deref(), Some("Review change"));
        let target = task.session.as_ref().unwrap();
        assert_eq!(target.host_id, "saved-child");
        assert_eq!(target.session_id, "remote");
        assert_eq!(target.provider, "ply");
        assert!(!target.connected);
        assert_eq!(
            workspaces[0].sessions[0].workflow_summary,
            Some(WorkflowStageSummary {
                total: 3,
                running: 0,
                waiting_approval: 0,
                waiting_question: 0,
                completed: 2,
                failed: 0,
            })
        );
        workspaces[1].connection = ConnectionPhase::Connected;
        workspaces[1].sessions[0].status = "question".into();
        associate(&mut workspaces, &[]);
        assert_eq!(
            workspaces[0].sessions[0].associated_tasks[2]
                .activity
                .status,
            "question"
        );
        assert_eq!(
            workspaces[0].sessions[0].workflow_summary,
            Some(WorkflowStageSummary {
                total: 3,
                running: 0,
                waiting_approval: 0,
                waiting_question: 1,
                completed: 2,
                failed: 0,
            })
        );
    }

    #[test]
    fn delegated_children_stay_hidden_across_archived_nested_and_missing_parents() {
        use kite_agent::sessions::{DelegationPolicy, SessionDelegation, SessionParent};

        let mut parent = record();
        parent.archived = true;
        let mut child = Record::draft("child".into(), "ply".into(), "Child".into(), None, 2);
        child.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "parent-host".into(),
                session_id: parent.id.clone(),
                provider: Some("codex".into()),
            }),
            spawned_by: None,
            label: Some("Child task".into()),
            role: Some("builder".into()),
            policy: DelegationPolicy::HumanInTheLoop,
            worktree_isolated: None,
            write_lock: None,
            inherited_from_parent: None,
        });
        let mut grandchild = Record::draft(
            "grandchild".into(),
            "antigravity".into(),
            "Grandchild".into(),
            None,
            3,
        );
        grandchild.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "child-host".into(),
                session_id: child.id.clone(),
                provider: Some("ply".into()),
            }),
            spawned_by: None,
            label: Some("Grandchild task".into()),
            role: Some("reviewer".into()),
            policy: DelegationPolicy::Strict,
            worktree_isolated: None,
            write_lock: None,
            inherited_from_parent: Some(true),
        });
        let mut orphan = Record::draft("orphan".into(), "dsh".into(), "Orphan".into(), None, 4);
        orphan.delegation = Some(SessionDelegation {
            parent: Some(SessionParent {
                machine: "deleted-host".into(),
                session_id: "missing-parent".into(),
                provider: None,
            }),
            spawned_by: None,
            label: Some("Orphan task".into()),
            role: None,
            policy: DelegationPolicy::Strict,
            worktree_isolated: None,
            write_lock: None,
            inherited_from_parent: None,
        });
        let workspace = |host: &str, records: Vec<Record>| HostConnection {
            host_id: host.into(),
            machine: Some(host.into()),
            connection: ConnectionPhase::Connected,
            connection_step: ConnectionStep::Idle,
            terminal_backend: TerminalBackendKind::HerdrCore,
            failure: None,
            resources: None,
            sessions: sessions::views(&records, &[], SessionSort::Newest),
            selected_session: None,
            providers: vec![],
            session_sort: SessionSort::Newest,
        };
        let mut workspaces = [
            workspace("parent-host", vec![parent.clone()]),
            workspace("child-host", vec![child.clone(), orphan]),
            workspace("grandchild-host", vec![grandchild.clone()]),
        ];
        associate(&mut workspaces, &[]);
        // Every session with delegation.parent remains a delegated_child regardless of parent state.
        assert!(!workspaces[0].sessions[0].delegated_child);
        assert!(workspaces[1].sessions.iter().all(|s| s.delegated_child));
        assert!(workspaces[2].sessions[0].delegated_child);
        // Root parent receives both child and grandchild in its flat associated tasks list.
        let root_ids: Vec<_> = workspaces[0].sessions[0]
            .associated_tasks
            .iter()
            .filter_map(|t| t.session.as_ref().map(|s| s.session_id.as_str()))
            .collect();
        assert_eq!(root_ids, vec!["child", "grandchild"]);
        // Descendants are returned leaves-first for cascading archive/stop.
        assert_eq!(
            descendants(&workspaces, &[], "parent-host", &parent.id),
            vec![
                ("grandchild-host".into(), "grandchild".into()),
                ("child-host".into(), "child".into()),
            ]
        );
    }
}
