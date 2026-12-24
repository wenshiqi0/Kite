use super::*;
use kite_agent::sessions::{SwarmInterest, TerminalInterest};

pub(super) enum ViewKind {
    Resources,
    Terminal(u64),
    Swarm(u64),
}

pub(super) struct WorkspaceView {
    core: Arc<AppCore>,
    kind: ViewKind,
}

pub struct WorkspaceSubscription {
    view: Mutex<Option<WorkspaceView>>,
}

impl WorkspaceSubscription {
    pub(super) fn new(view: WorkspaceView) -> Self {
        Self {
            view: Mutex::new(Some(view)),
        }
    }

    pub fn cancel_subscription(&self) {
        lock(&self.view).take();
    }
}

impl Drop for WorkspaceView {
    fn drop(&mut self) {
        match self.kind {
            ViewKind::Resources => {
                let mut views = lock(&self.core.resource_views);
                *views -= 1;
                if *views == 0 {
                    self.core
                        .workspace_interest
                        .send_modify(|state| state.resources = false);
                }
            }
            ViewKind::Terminal(token) => {
                self.core.workspace_interest.send_if_modified(|state| {
                    if state
                        .terminal
                        .as_ref()
                        .is_some_and(|view| view.token == token)
                    {
                        state.terminal = None;
                        true
                    } else {
                        false
                    }
                });
            }
            ViewKind::Swarm(token) => {
                self.core.workspace_interest.send_if_modified(|state| {
                    if state.swarm.as_ref().is_some_and(|view| view.token == token) {
                        state.swarm = None;
                        true
                    } else {
                        false
                    }
                });
            }
        }
    }
}

pub(super) type SwarmUpdate = Option<(u64, Arc<SwarmSnapshot>)>;

pub struct SwarmSubscription {
    token: u64,
    view: Mutex<Option<WorkspaceView>>,
    updates: AsyncMutex<tokio::sync::watch::Receiver<SwarmUpdate>>,
    closed: Notify,
}

impl SwarmSubscription {
    pub fn close(&self) {
        lock(&self.view).take();
        self.closed.notify_one();
    }

    pub async fn next(&self) -> Option<SwarmSnapshot> {
        let mut updates = self.updates.lock().await;
        loop {
            if lock(&self.view).is_none() {
                return None;
            }
            tokio::select! {
                _ = self.closed.notified() => return None,
                update = updates.changed() => update.ok()?,
            }
            if let Some((token, snapshot)) = updates.borrow_and_update().as_ref()
                && *token == self.token
            {
                return Some(snapshot.as_ref().clone());
            }
        }
    }
}

impl AppCore {
    pub(super) fn watch_resources(self: &Arc<Self>) -> WorkspaceView {
        let mut views = lock(&self.resource_views);
        *views += 1;
        if *views == 1 {
            self.workspace_interest
                .send_modify(|state| state.resources = true);
        }
        WorkspaceView {
            core: self.clone(),
            kind: ViewKind::Resources,
        }
    }

    pub(super) fn watch_terminal(self: &Arc<Self>, id: &str) -> Result<WorkspaceView, AppError> {
        let c = self.connection()?;
        let key = self
            .selected()
            .ok_or_else(|| AppError::State("no selected conversation".into()))?;
        let binding = self
            .read_live(&key, |live| live.active_agent().cloned())
            .flatten()
            .filter(|binding| binding.terminal == id)
            .ok_or_else(|| AppError::State("selected agent changed".into()))?;
        let agent = self
            .snapshot()
            .agents
            .into_iter()
            .find(|agent| {
                agent.terminal_id == id && AgentKey::new(&c.host.id, agent) == binding.key
            })
            .ok_or_else(|| AppError::State("agent session changed".into()))?;
        let token = self.workspace_view_token.fetch_add(1, Ordering::Relaxed);
        self.workspace_interest.send_modify(|state| {
            state.terminal = Some(TerminalInterest {
                token,
                pane: agent.pane_id,
                agent: agent.terminal_id,
                session: agent.agent_session,
            });
        });
        self.workspace_wake.notify_one();
        Ok(WorkspaceView {
            core: self.clone(),
            kind: ViewKind::Terminal(token),
        })
    }

    pub(super) fn apply_terminal_push(&self, c: &Connected, update: &serde_json::Value) {
        if self.generation.load(Ordering::SeqCst) != c.generation
            || !self.observer.history_visible()
        {
            return;
        }
        let terminal = self.workspace_interest.borrow().terminal.clone();
        let Some(terminal) =
            terminal.filter(|interest| update["token"].as_u64() == Some(interest.token))
        else {
            return;
        };
        let (Some(key), Some(text)) = (self.selected(), update["text"].as_str()) else {
            return;
        };
        let Some(agent) = self.snapshot().agents.into_iter().find(|agent| {
            agent.terminal_id == terminal.agent
                && agent.pane_id == terminal.pane
                && agent.agent_session == terminal.session
        }) else {
            return;
        };
        let expected = AgentKey::new(&c.host.id, &agent);
        self.update_live(&key, |live| {
            if live
                .active_agent()
                .is_some_and(|binding| binding.key == expected)
            {
                live.agent_output = text.to_owned();
            }
        });
    }

    pub(super) fn watch_swarm(
        self: &Arc<Self>,
        session: String,
        expanded: bool,
    ) -> Result<Option<SwarmSubscription>, AppError> {
        let c = self.connection()?;
        if !c.supports_workspace_watch {
            return Ok(None);
        }
        let record = self
            .session_record(&c.host.id, &session)
            .filter(|record| record.provider == "antigravity")
            .ok_or_else(|| AppError::State("swarm session unavailable".into()))?;
        let token = self.workspace_view_token.fetch_add(1, Ordering::Relaxed);
        let updates = self.swarm_updates.subscribe();
        self.workspace_interest.send_modify(|state| {
            state.swarm = Some(SwarmInterest {
                token,
                session: record.id,
                expanded,
            });
        });
        Ok(Some(SwarmSubscription {
            token,
            view: Mutex::new(Some(WorkspaceView {
                core: self.clone(),
                kind: ViewKind::Swarm(token),
            })),
            updates: AsyncMutex::new(updates),
            closed: Notify::new(),
        }))
    }

    pub(super) fn apply_swarm_push(&self, c: &Connected, update: &serde_json::Value) {
        if self.generation.load(Ordering::SeqCst) != c.generation {
            return;
        }
        let Some(token) = update["token"].as_u64() else {
            return;
        };
        if self
            .workspace_interest
            .borrow()
            .swarm
            .as_ref()
            .is_none_or(|view| view.token != token)
        {
            return;
        }
        let snapshot = serde_json::to_vec(&update["snapshot"])
            .ok()
            .and_then(|bytes| swarm::parse_swarm_snapshot(&bytes).ok())
            .unwrap_or_else(SwarmSnapshot::unavailable);
        self.swarm_updates
            .send_replace(Some((token, Arc::new(snapshot))));
    }
}
