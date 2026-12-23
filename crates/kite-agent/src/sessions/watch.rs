//! Consecutive deltas are applied here, before coalescing updates for the UI.
use super::{Catalog, CatalogCache, MAX_CATALOG_RESPONSE, Record, composer};
use kite_ssh::Session;
use serde::Deserialize;
use std::{collections::HashMap, io::Read, sync::Arc};
use tokio::{io::AsyncReadExt, sync::watch, task::JoinHandle};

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
    task: JoinHandle<()>,
}
impl Drop for CatalogWatch {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl CatalogWatch {
    pub fn start(ssh: Arc<Session>, initial: &CatalogCache) -> Self {
        let (sender, receiver) = watch::channel(None);
        let mut snapshot = initial.snapshot.clone();
        let command = composer::helper_command(&format!(
            "catalog-watch --name {}",
            composer::quote(initial.stamp())
        ));
        let task = tokio::spawn(async move {
            let Ok(mut stream) = ssh.open_subscription(&command).await else {
                return;
            };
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
                let Ok(update) = serde_json::from_slice::<Update>(&payload) else {
                    return;
                };
                if update.apply(&mut snapshot).is_none() {
                    return;
                }
                if sender
                    .send(snapshot.as_ref().map(|(_, c)| c.clone()))
                    .is_err()
                {
                    return;
                }
            }
        });
        Self { receiver, task }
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
    pub async fn notified(&mut self) {
        let _ = self.receiver.changed().await;
        // The polling loop must still see the pending publication after waking.
        self.receiver.mark_changed();
    }
}
