//! Private turn/start parameters for the local ACP CLI/MCP. No preference files,
//! session metadata or provider inputs are written here.
use super::{Error, Result};
use crate::StandaloneDefaults;
use serde_json::Value;
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};
use tokio::sync::Notify;

const MAX_LINE: usize = 2 * 1024 * 1024;

struct Pending {
    request: Value,
    thread: String,
    params: Option<Value>,
}

struct Active {
    owner: Arc<()>,
    thread: String,
    id: String,
    params: Value,
}

// At most one accepted message supplies a pane's parameters, even when
// several clients observe that pane or append to the same turn.
#[derive(Clone, Default)]
pub(super) struct Turns(Arc<Mutex<BTreeMap<String, Active>>>);

pub(super) struct Proxy {
    wake: Arc<Notify>,
    pane: String,
    owner: Arc<()>,
    pending: Mutex<Option<Pending>>,
    turns: Turns,
}

impl Turns {
    pub fn open(&self, pane: &str, wake: Arc<Notify>) -> Arc<Proxy> {
        Arc::new(Proxy {
            wake,
            pane: pane.into(),
            owner: Arc::new(()),
            pending: Mutex::new(None),
            turns: self.clone(),
        })
    }

    pub fn current(&self, pane: &str, thread: &str) -> Value {
        self.0
            .lock()
            .unwrap()
            .get(pane)
            .filter(|turn| turn.thread == thread)
            .map_or(Value::Null, |turn| turn.params.clone())
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        self.release(None);
    }
}

#[derive(Default)]
pub(super) struct ProxyInput {
    pending: Vec<u8>,
    last_wake: Option<std::time::Instant>,
}

impl ProxyInput {
    pub fn filter(&mut self, context: Option<&Proxy>, data: Vec<u8>) -> Result<Vec<u8>> {
        let Some(proxy) = context else {
            return Ok(data);
        };
        if !data.is_empty()
            && self
                .last_wake
                .is_none_or(|t| t.elapsed() >= std::time::Duration::from_secs(1))
        {
            self.last_wake = Some(std::time::Instant::now());
            proxy.wake.notify_one();
        }
        proxy.input(&mut self.pending, data)
    }

    pub fn incomplete(&self) -> bool {
        !self.pending.is_empty()
    }
}

impl Proxy {
    // The client uses NDJSON. Keep arbitrary frame splits out of provider JSON.
    pub fn input(&self, pending: &mut Vec<u8>, data: Vec<u8>) -> Result<Vec<u8>> {
        if pending.is_empty()
            && data.ends_with(b"\n")
            && !data.windows(12).any(|w| w == b"\"turn/start\"")
        {
            return Ok(data);
        }
        let prefix = pending.len();
        pending.extend(data);
        let mut output = Vec::new();
        let mut start = 0;
        while let Some(end) = pending[start.max(prefix)..]
            .iter()
            .position(|b| *b == b'\n')
            .map(|n| n + start.max(prefix))
        {
            let line = &pending[start..end];
            if line.len() > MAX_LINE {
                return Err(Error::Protocol("oversized proxy request"));
            }
            if line.windows(12).any(|w| w == b"\"turn/start\"")
                && let Ok(mut request) = serde_json::from_slice::<Value>(line)
                && request["method"] == "turn/start"
            {
                let params = request["params"]
                    .as_object_mut()
                    .and_then(|obj| obj.remove("_kiteStandalone"));
                let params = params
                    .map(|value| {
                        let defaults: StandaloneDefaults = serde_json::from_value(value)?;
                        defaults
                            .validate()
                            .map_err(|_| Error::Protocol("invalid standalone parameters"))?;
                        Ok::<_, Error>(serde_json::to_value(defaults)?)
                    })
                    .transpose()?;
                let filtered = params.is_some();
                if let Some(thread) = request["params"]["threadId"]
                    .as_str()
                    .filter(|s| s.len() == 36)
                {
                    *self.pending.lock().unwrap() = Some(Pending {
                        thread: thread.into(),
                        request: request["id"].clone(),
                        params,
                    });
                } else if filtered {
                    return Err(Error::Protocol("invalid standalone thread"));
                }
                if filtered {
                    serde_json::to_writer(&mut output, &request)?;
                    output.push(b'\n');
                    start = end + 1;
                    continue;
                }
            }
            output.extend_from_slice(&pending[start..=end]);
            start = end + 1;
        }
        pending.drain(..start);
        if pending.len() > MAX_LINE {
            return Err(Error::Protocol("oversized proxy request"));
        }
        Ok(output)
    }

    fn release(&self, completed: Option<&str>) {
        let mut turns = self.turns.0.lock().unwrap();
        if turns.get(&self.pane).is_some_and(|t| {
            Arc::ptr_eq(&t.owner, &self.owner) && completed.is_none_or(|id| id == t.id)
        }) {
            turns.remove(&self.pane);
        }
    }

    // Accept only the receipt of this connection's request. A failed start
    // or an observer's notification cannot override the current selection.
    pub fn output(&self, pending: &mut Vec<u8>, data: &[u8]) {
        let mut waiting = self.pending.lock().unwrap();
        // The registry holds the second owner reference only while this proxy
        // has active parameters. Do not parse the normal stream of deltas.
        if waiting.is_none() && Arc::strong_count(&self.owner) == 1 {
            pending.clear();
            return;
        }
        for chunk in data.split_inclusive(|b| *b == b'\n') {
            if pending.len() + chunk.len() > MAX_LINE {
                pending.clear();
                continue;
            }
            pending.extend_from_slice(chunk);
            if !chunk.ends_with(b"\n") {
                continue;
            }
            if waiting.is_none() && !pending.windows(16).any(|w| w == b"\"turn/completed\"") {
                pending.clear();
                continue;
            }
            let row = serde_json::from_slice::<Value>(pending);
            pending.clear();
            let Ok(row) = row else { continue };
            if row.get("method").is_none()
                && waiting
                    .as_ref()
                    .is_some_and(|p| row.get("id") == Some(&p.request))
            {
                let request = waiting.take().unwrap();
                if let Some(id) = row["result"]["turn"]["id"].as_str() {
                    let mut turns = self.turns.0.lock().unwrap();
                    if let Some(params) = request.params {
                        turns.insert(
                            self.pane.clone(),
                            Active {
                                owner: self.owner.clone(),
                                thread: request.thread,
                                id: id.to_owned(),
                                params,
                            },
                        );
                    } else {
                        turns.remove(&self.pane);
                    }
                }
            } else if row["method"] == "turn/completed"
                && let Some(id) = row["params"]["turn"]["id"].as_str()
            {
                self.release(Some(id));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const THREAD: &str = "11111111-2222-3333-4444-555555555555";

    #[test]
    fn a_turn_requires_its_own_receipt_and_ends_on_error_disconnect_or_completion() {
        let turns = Turns::default();
        let open = || turns.open("pane", Arc::new(Notify::new()));
        let active = || turns.current("pane", THREAD);
        let proxy = open();
        let observer = open();
        let plain = format!(
            "{}\n",
            json!({"method":"turn/start", "id":4,"params":{"threadId":THREAD,"input":[]}})
        )
        .into_bytes();
        let mut input = ProxyInput::default();
        assert_eq!(input.filter(Some(&proxy), plain.clone()).unwrap(), plain);
        let params = json!({"policy":"strict"});
        let request = format!("{}\n",json!({"method":"turn/start","id":4,"params":{"threadId":THREAD,"input":[],"_kiteStandalone":params}})).into_bytes();
        let start = || proxy.input(&mut vec![], request.clone()).unwrap();
        let mut replies = Vec::new();
        let accepted = b"{\"id\":4,\"result\":{\"turn\":{\"id\":\"t1\"}}}\n";
        assert_eq!(start(), plain);
        proxy.output(&mut replies, b"{\"id\":4,\"error\":{\"code\":-1}}\n");
        proxy.output(&mut replies, accepted);
        assert!(active().is_null());
        start();
        observer.output(&mut replies, accepted);
        assert!(active().is_null());
        for chunk in accepted.chunks(3) {
            proxy.output(&mut replies, chunk);
        }
        assert_eq!(active(), params);
        proxy.output(
            &mut replies,
            b"{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"id\":\"another\"}}}\n",
        );
        assert_eq!(active(), params);
        for chunk in
            b"{\"method\":\"turn/completed\",\"params\":{\"turn\":{\"id\":\"t1\"}}}\n".chunks(4)
        {
            proxy.output(&mut replies, chunk);
        }
        assert!(active().is_null());
        start();
        proxy.output(&mut replies, accepted);
        assert_eq!(active(), params);
        // A second client observing the same pane takes over only on success.
        assert_eq!(input.filter(Some(&observer), plain.clone()).unwrap(), plain);
        observer.output(&mut replies, b"{\"id\":4,\"error\":{\"code\":-1}}\n");
        assert_eq!(active(), params);
        input.filter(Some(&observer), plain).unwrap();
        observer.output(&mut replies, accepted);
        assert!(active().is_null());
        drop(observer);
        assert!(active().is_null());
        start();
        proxy.output(&mut replies, accepted);
        drop(proxy);
        assert!(active().is_null());
    }
}
