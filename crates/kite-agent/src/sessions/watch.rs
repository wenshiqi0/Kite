//! Consecutive deltas are applied here, before coalescing updates for the UI.
use super::{Catalog, CatalogCache, MAX_CATALOG_RESPONSE, Record, composer};
use kite_ssh::Session;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{collections::HashMap, io::Read, sync::Arc};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::watch,
    task::JoinHandle,
};

#[derive(Deserialize)]
struct Update {
    stamp: String,
    base: Option<String>,
    revision: u64,
    now_ms: i64,
    changed: Vec<Record>,
    order: Option<Vec<String>>,
}

impl Update {
    fn apply(self, snapshot: &mut Option<(String, Catalog)>) -> Option<()> {
        if self.stamp.len() != 64
            || !self.stamp.bytes().all(|b| b.is_ascii_hexdigit())
            || self.changed.len() > 1024
        {
            return None;
        }
        let sessions = if let Some(base) = self.base {
            let (known, old) = snapshot.as_ref()?;
            if &base != known || self.revision < old.revision {
                return None;
            }
            let mut rows: HashMap<_, _> = old
                .sessions
                .iter()
                .cloned()
                .map(|record| (record.id.clone(), record))
                .collect();
            for record in self.changed {
                rows.insert(record.id.clone(), record);
            }
            if let Some(order) = self.order {
                if order.len() > 1024 {
                    return None;
                }
                order
                    .iter()
                    .map(|id| rows.remove(id))
                    .collect::<Option<Vec<_>>>()?
            } else {
                if rows.len() != old.sessions.len() {
                    return None;
                }
                old.sessions
                    .iter()
                    .map(|r| rows.remove(&r.id))
                    .collect::<Option<Vec<_>>>()?
            }
        } else {
            self.changed
        };
        *snapshot = Some((
            self.stamp,
            Catalog {
                revision: self.revision,
                now_ms: self.now_ms,
                sessions,
            },
        ));
        Some(())
    }
}

pub struct CatalogWatch {
    receiver: watch::Receiver<Option<Catalog>>,
    workspace: watch::Receiver<WorkspaceSnapshot>,
    task: JoinHandle<()>,
}

#[derive(Clone, Default)]
pub struct WorkspaceSnapshot {
    pub inventory: Option<Arc<Value>>,
    pub facts: Option<Arc<Value>>,
    pub history: Option<Arc<Value>>,
    pub notifications: Option<Arc<Value>>,
    pub admission: Option<Arc<Value>>,
    pub resources: Option<Arc<Value>>,
    pub terminal: Option<Arc<Value>>,
    pub swarm: Option<Arc<Value>>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct WorkspaceInterest {
    pub resources: bool,
    pub history: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub history_receipts: Option<HistoryInterest>,
    pub terminal: Option<TerminalInterest>,
    pub swarm: Option<SwarmInterest>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct HistoryInterest {
    pub cursor: Option<crate::history::HistoryCursor>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct SwarmInterest {
    pub token: u64,
    pub session: String,
    pub expanded: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TerminalInterest {
    pub token: u64,
    pub pane: String,
    pub agent: String,
    pub session: Option<kite_terminal::api::AgentSession>,
}

#[derive(Deserialize)]
#[serde(tag = "topic", content = "value", rename_all = "snake_case")]
enum WorkspaceUpdate {
    Inventory(Value),
    Facts(FactDelta),
    History(Value),
    Notifications(Value),
    Admission(Value),
    Resources(Value),
    Terminal(Value),
    Swarm(Value),
    #[serde(other)]
    Unknown,
}

impl WorkspaceSnapshot {
    fn apply(&mut self, update: WorkspaceUpdate) -> Option<()> {
        let (slot, value) = match update {
            WorkspaceUpdate::Inventory(value) => (&mut self.inventory, value),
            WorkspaceUpdate::Facts(delta) => {
                self.facts = Some(Arc::new(delta.apply(self.facts.as_deref())?));
                return Some(());
            }
            WorkspaceUpdate::History(value) => (&mut self.history, value),
            WorkspaceUpdate::Notifications(value) => (&mut self.notifications, value),
            WorkspaceUpdate::Admission(value) => (&mut self.admission, value),
            WorkspaceUpdate::Resources(value) => (&mut self.resources, value),
            WorkspaceUpdate::Terminal(value) => (&mut self.terminal, value),
            WorkspaceUpdate::Swarm(value) => (&mut self.swarm, value),
            WorkspaceUpdate::Unknown => return Some(()),
        };
        *slot = Some(Arc::new(value));
        Some(())
    }
}

#[derive(Deserialize)]
struct FactDelta {
    changed: Vec<Value>,
    removed: Vec<String>,
}

impl FactDelta {
    fn apply(self, previous: Option<&Value>) -> Option<Value> {
        if self.changed.len() > 1024 || self.removed.len() > 1024 {
            return None;
        }
        fn id(row: &Value) -> Option<&str> {
            row["session_id"]
                .as_str()
                .filter(|id| !id.is_empty() && id.len() <= 128)
        }
        let mut facts = std::collections::BTreeMap::new();
        if let Some(rows) = previous.and_then(|value| value["facts"].as_array()) {
            for row in rows {
                facts.insert(id(row)?.to_owned(), row.clone());
            }
        }
        for id in self.removed {
            facts.remove(&id);
        }
        for row in self.changed {
            facts.insert(id(&row)?.to_owned(), row);
        }
        if facts.len() > 1024 {
            return None;
        }
        Some(serde_json::json!({"facts": facts.into_values().collect::<Vec<_>>()}))
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Frame {
    Catalog(Update),
    Workspace { workspace: WorkspaceUpdate },
}

impl Drop for CatalogWatch {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl CatalogWatch {
    pub fn start(ssh: Arc<Session>, initial: &CatalogCache) -> Self {
        Self::start_inner(ssh, initial, None)
    }

    pub fn start_workspace(
        ssh: Arc<Session>,
        initial: &CatalogCache,
        terminal: &str,
        interest: watch::Receiver<WorkspaceInterest>,
    ) -> Self {
        Self::start_inner(ssh, initial, Some((terminal, interest)))
    }

    fn start_inner(
        ssh: Arc<Session>,
        initial: &CatalogCache,
        workspace: Option<(&str, watch::Receiver<WorkspaceInterest>)>,
    ) -> Self {
        let (sender, receiver) = watch::channel(None);
        let (workspace_sender, workspace_receiver) = watch::channel(WorkspaceSnapshot::default());
        let mut snapshot = initial.snapshot.clone();
        let mut args = format!("catalog-watch --name {}", composer::quote(initial.stamp()));
        let interest = workspace.map(|(terminal, interest)| {
            args.push_str(&format!(" --terminal-path {}", composer::quote(terminal)));
            interest
        });
        let command = composer::helper_command(&args);
        let task = tokio::spawn(async move {
            let Ok(stream) = ssh.open_subscription(&command).await else {
                return;
            };
            let (mut stream, mut input) = tokio::io::split(stream);
            let send_interest = async move {
                let Some(mut interest) = interest else {
                    std::future::pending::<()>().await;
                    return;
                };
                loop {
                    let value = interest.borrow_and_update().clone();
                    let Ok(mut line) = serde_json::to_vec(&value) else {
                        return;
                    };
                    line.push(b'\n');
                    if input.write_all(&line).await.is_err() || interest.changed().await.is_err() {
                        return;
                    }
                }
            };
            let read_frames = async move {
                let mut workspace = WorkspaceSnapshot::default();
                loop {
                    let length = if sender.borrow().is_none() {
                        let Ok(Ok(length)) =
                            tokio::time::timeout(super::Duration::from_secs(12), stream.read_u32())
                                .await
                        else {
                            return;
                        };
                        length
                    } else {
                        let Ok(length) = stream.read_u32().await else {
                            return;
                        };
                        length
                    };
                    if length == 0 || length as usize > MAX_CATALOG_RESPONSE {
                        return;
                    }
                    let mut compressed = vec![0; length as usize];
                    if !matches!(
                        tokio::time::timeout(
                            super::Duration::from_secs(15),
                            stream.read_exact(&mut compressed)
                        )
                        .await,
                        Ok(Ok(_))
                    ) {
                        return;
                    }
                    let mut payload = Vec::new();
                    if flate2::read::GzDecoder::new(compressed.as_slice())
                        .take(MAX_CATALOG_RESPONSE as u64 + 1)
                        .read_to_end(&mut payload)
                        .is_err()
                        || payload.len() > MAX_CATALOG_RESPONSE
                    {
                        return;
                    }
                    let Ok(update) = serde_json::from_slice::<Frame>(&payload) else {
                        return;
                    };
                    match update {
                        Frame::Catalog(update) => {
                            if update.apply(&mut snapshot).is_none()
                                || sender
                                    .send(snapshot.as_ref().map(|(_, c)| c.clone()))
                                    .is_err()
                            {
                                return;
                            }
                        }
                        Frame::Workspace { workspace: update } => {
                            if workspace.apply(update).is_none()
                                || workspace_sender.send(workspace.clone()).is_err()
                            {
                                return;
                            }
                        }
                    }
                }
            };
            tokio::select! {
                _ = send_interest => {},
                _ = read_frames => {},
            }
        });
        Self {
            receiver,
            workspace: workspace_receiver,
            task,
        }
    }
    pub fn latest(&mut self) -> Option<Catalog> {
        self.receiver.borrow_and_update().clone()
    }
    pub fn changed(&self) -> bool {
        self.receiver.has_changed().unwrap_or(true)
    }
    pub fn stopped(&self) -> bool {
        self.receiver.has_changed().is_err()
    }
    pub fn workspace(&mut self) -> WorkspaceSnapshot {
        self.workspace.borrow_and_update().clone()
    }
    pub async fn notified(&mut self) {
        tokio::select! {
            _ = self.receiver.changed() => self.receiver.mark_changed(),
            _ = self.workspace.changed() => self.workspace.mark_changed(),
        }
    }
}
