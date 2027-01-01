//! Atomic public application storage. Private keys never belong in this file.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
#[cfg(unix)]
use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

// Windows cannot open a directory with File::open or FlushFileBuffers it.
// NamedTempFile::persist already atomically replaces the destination there.
fn sync_directory(directory: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    File::open(directory)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = directory;
    Ok(())
}

fn document_path_in(directory: &Path, name: &str) -> Result<PathBuf, StoreError> {
    if name.is_empty()
        || name.len() > 64
        || !name.bytes().all(|c| c.is_ascii_lowercase() || c == b'-')
    {
        return Err(StoreError::InvalidDocument);
    }
    Ok(directory.join(format!("{name}.json")))
}

fn atomic_write_bytes(path: &Path, bytes: &[u8]) -> Result<(), StoreError> {
    let directory = path.parent().expect("store file parent");
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    {
        let mut writer = BufWriter::with_capacity(64 * 1024, &mut file);
        writer.write_all(bytes)?;
        writer.flush()?;
    }
    file.as_file().sync_all()?;
    file.persist(path).map_err(|e| e.error)?;
    sync_directory(directory)?;
    Ok(())
}

/// Atomically persist pre-serialized JSON document bytes to `<directory>/<name>.json`.
/// Safe to invoke from `spawn_blocking` without holding in-memory store locks.
pub fn write_document_bytes(directory: &Path, name: &str, bytes: &[u8]) -> Result<(), StoreError> {
    let path = document_path_in(directory, name)?;
    atomic_write_bytes(&path, bytes)
}

/// Atomically persist pre-serialized `hosts.json` bytes to `<directory>/hosts.json`.
pub fn write_hosts_bytes(directory: &Path, bytes: &[u8]) -> Result<(), StoreError> {
    atomic_write_bytes(&directory.join("hosts.json"), bytes)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Host {
    pub id: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    #[serde(alias = "herdr_path")]
    pub terminal_path: Option<String>,
    pub stream_host: Option<String>,
    pub sunshine_port: u16,
}

impl Host {
    pub fn address(&self) -> String {
        address(&self.host, self.port)
    }
}

pub fn address(host: &str, port: u16) -> String {
    format!("{}:{port}", host.trim().to_lowercase())
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairedServer {
    pub certificate_pem: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Data {
    pub version: u32,
    pub hosts: Vec<Host>,
    pub selected_host: Option<String>,
    #[serde(default)]
    pub trusted_keys: BTreeMap<String, String>,
    #[serde(default)]
    pub paired_servers: BTreeMap<String, PairedServer>,
    #[serde(default)]
    pub completed_imports: BTreeSet<String>,
    #[serde(default)]
    pub device_id: String,
}

impl Default for Data {
    fn default() -> Self {
        Self {
            version: 1,
            hosts: Vec::new(),
            selected_host: None,
            trusted_keys: BTreeMap::new(),
            paired_servers: BTreeMap::new(),
            completed_imports: BTreeSet::new(),
            device_id: String::new(),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("invalid public store: {0}")]
    Json(#[from] serde_json::Error),
    #[error("unsupported store version {0}")]
    UnsupportedVersion(u32),
    #[error("conflicting trusted keys for {0}")]
    ConflictingTrust(String),
    #[error("invalid legacy address {0}")]
    InvalidAddress(String),
    #[error("invalid public document name")]
    InvalidDocument,
}

pub struct Store {
    path: PathBuf,
    data: Data,
}

impl Store {
    pub fn open(directory: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(directory)?;
        let path = directory.join("hosts.json");
        let data: Data = match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Data::default(),
            Err(e) => return Err(e.into()),
        };
        if data.version != 1 {
            return Err(StoreError::UnsupportedVersion(data.version));
        }
        Ok(Self { path, data })
    }

    pub fn data(&self) -> &Data {
        &self.data
    }

    pub fn directory(&self) -> &Path {
        self.path.parent().expect("store parent")
    }

    pub fn set_data_in_memory(&mut self, data: Data) -> Result<(PathBuf, Vec<u8>), StoreError> {
        let bytes = serde_json::to_vec_pretty(&data)?;
        self.data = data;
        Ok((self.directory().to_path_buf(), bytes))
    }

    fn document_path(&self, name: &str) -> Result<PathBuf, StoreError> {
        document_path_in(self.directory(), name)
    }

    pub fn read_document<T: serde::de::DeserializeOwned>(
        &self,
        name: &str,
    ) -> Result<Option<T>, StoreError> {
        match fs::read(self.document_path(name)?) {
            Ok(bytes) => Ok(Some(serde_json::from_slice(&bytes)?)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    pub fn write_document<T: Serialize>(&self, name: &str, value: &T) -> Result<(), StoreError> {
        let bytes = serde_json::to_vec(value)?;
        write_document_bytes(self.directory(), name, &bytes)
    }

    pub fn remove_document(&self, name: &str) -> Result<(), StoreError> {
        let path = self.document_path(name)?;
        match fs::remove_file(&path) {
            Ok(()) => sync_directory(path.parent().expect("document parent"))?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        Ok(())
    }

    /// Commit a complete replacement before exposing it to readers.
    pub fn commit(&mut self, data: Data) -> Result<(), StoreError> {
        let bytes = serde_json::to_vec_pretty(&data)?;
        write_hosts_bytes(self.directory(), &bytes)?;
        self.data = data;
        Ok(())
    }

    /// Pins `public_key` for `host_address` (normalized to `host:port`) atomically.
    pub fn trust_host(&mut self, host_address: &str, public_key: String) -> Result<(), StoreError> {
        let normalized = normalize_address(host_address)?;
        let mut next = self.data.clone();
        next.trusted_keys.insert(normalized, public_key);
        self.commit(next)
    }

    /// Removes the pinned host key for `host_address` and any Sunshine pairing for `host_id`.
    pub fn forget_host(&mut self, host_address: &str, host_id: &str) -> Result<(), StoreError> {
        let mut next = self.data.clone();
        if let Ok(normalized) = normalize_address(host_address) {
            next.trusted_keys.remove(&normalized);
        }
        next.trusted_keys.remove(host_address);
        next.paired_servers.remove(host_id);
        self.commit(next)
    }

    /// Native M1 data is imported once, atomically, without regenerating identity.
    pub fn import_legacy(
        &mut self,
        source: &str,
        host: Option<Host>,
        keys: &[(String, String)],
    ) -> Result<(), StoreError> {
        if self.data.completed_imports.contains(source) {
            return Ok(());
        }
        let mut next = self.data.clone();
        for (old_address, key) in keys {
            let normalized = normalize_address(old_address)?;
            if let Some(existing) = next.trusted_keys.get(&normalized)
                && !same_key(existing, key)
            {
                return Err(StoreError::ConflictingTrust(normalized));
            }
            next.trusted_keys.insert(normalized, key.clone());
        }
        if let Some(host) = host
            && !next
                .hosts
                .iter()
                .any(|h| h.address() == host.address() && h.username == host.username)
        {
            next.selected_host.get_or_insert_with(|| host.id.clone());
            next.hosts.push(host);
        }
        next.completed_imports.insert(source.to_owned());
        self.commit(next)
    }
}

fn normalize_address(raw: &str) -> Result<String, StoreError> {
    let (host, port) = raw
        .rsplit_once(':')
        .ok_or_else(|| StoreError::InvalidAddress(raw.to_owned()))?;
    let port = port
        .parse::<u16>()
        .ok()
        .filter(|p| *p != 0)
        .ok_or_else(|| StoreError::InvalidAddress(raw.to_owned()))?;
    Ok(address(host, port))
}

fn same_key(a: &str, b: &str) -> bool {
    a.split_whitespace()
        .take(2)
        .eq(b.split_whitespace().take(2))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host() -> Host {
        Host {
            id: "legacy-1".into(),
            host: "Example.LOCAL".into(),
            port: 22,
            username: "kite".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        }
    }

    #[test]
    fn migrates_every_pin_and_host_once_and_survives_reopening() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::open(dir.path()).unwrap();
        let keys = vec![
            ("EXAMPLE.local:022".into(), "ssh-ed25519 AAAA first".into()),
            ("other.local:2222".into(), "ssh-ed25519 BBBB second".into()),
        ];
        store
            .import_legacy("android-m1", Some(host()), &keys)
            .unwrap();
        store
            .import_legacy("android-m1", Some(host()), &keys)
            .unwrap();
        let reopened = Store::open(dir.path()).unwrap();
        assert_eq!(reopened.data().hosts.len(), 1);
        assert_eq!(reopened.data().selected_host.as_deref(), Some("legacy-1"));
        assert_eq!(reopened.data().trusted_keys.len(), 2);
        assert_eq!(reopened.data().trusted_keys["example.local:22"], keys[0].1);
        assert!(reopened.data().completed_imports.contains("android-m1"));
    }

    #[test]
    fn conflicting_normalized_pins_leave_the_previous_file_untouched() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::open(dir.path()).unwrap();
        store.commit(Data::default()).unwrap();
        let before = fs::read(dir.path().join("hosts.json")).unwrap();
        let keys = vec![
            ("host:22".into(), "ssh-ed25519 AAAA".into()),
            ("HOST:022".into(), "ssh-ed25519 BBBB".into()),
        ];
        assert!(matches!(
            store.import_legacy("android-m1", Some(host()), &keys),
            Err(StoreError::ConflictingTrust(_))
        ));
        assert_eq!(fs::read(dir.path().join("hosts.json")).unwrap(), before);
        assert!(store.data().completed_imports.is_empty());
    }

    #[test]
    fn loads_existing_store_and_preserves_trusted_keys_and_device_id_across_commit() {
        let dir = tempfile::tempdir().unwrap();
        let mut legacy_host = serde_json::to_value(host()).unwrap();
        legacy_host.as_object_mut().unwrap().remove("terminal_path");
        legacy_host["herdr_path"] = serde_json::json!("/owned/herdr-core");
        let existing_json = serde_json::json!({
            "version": 1,
            "hosts": [legacy_host],
            "selected_host": "legacy-1",
            "trusted_keys": {
                "example.local:22": "ssh-ed25519 AAAA legacy"
            },
            "paired_servers": {
                "legacy-1": { "certificate_pem": "-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----" }
            },
            "completed_imports": ["android-m1"],
            "device_id": "device-1234"
        });
        fs::write(
            dir.path().join("hosts.json"),
            serde_json::to_vec_pretty(&existing_json).unwrap(),
        )
        .unwrap();

        let mut store = Store::open(dir.path()).unwrap();
        assert_eq!(store.data().hosts.len(), 1);
        assert_eq!(
            store.data().hosts[0].terminal_path.as_deref(),
            Some("/owned/herdr-core")
        );
        assert_eq!(store.data().selected_host.as_deref(), Some("legacy-1"));
        assert_eq!(
            store
                .data()
                .trusted_keys
                .get("example.local:22")
                .map(String::as_str),
            Some("ssh-ed25519 AAAA legacy")
        );
        assert_eq!(store.data().device_id, "device-1234");
        assert!(store.data().paired_servers.contains_key("legacy-1"));
        assert!(store.data().completed_imports.contains("android-m1"));

        let mut next = store.data().clone();
        next.hosts.push(Host {
            id: "lan-2".into(),
            host: "192.168.1.50".into(),
            port: 22,
            username: "kite".into(),
            terminal_path: None,
            stream_host: None,
            sunshine_port: 47989,
        });
        store.commit(next).unwrap();

        let reopened = Store::open(dir.path()).unwrap();
        assert_eq!(reopened.data().hosts.len(), 2);
        assert_eq!(
            reopened.data().hosts[0].terminal_path.as_deref(),
            Some("/owned/herdr-core")
        );
        assert_eq!(
            reopened
                .data()
                .trusted_keys
                .get("example.local:22")
                .map(String::as_str),
            Some("ssh-ed25519 AAAA legacy")
        );
        assert_eq!(reopened.data().device_id, "device-1234");
        assert!(reopened.data().paired_servers.contains_key("legacy-1"));
        assert!(reopened.data().completed_imports.contains("android-m1"));
    }

    #[test]
    fn loads_store_missing_trusted_keys_and_supports_trust_and_forget_host() {
        let dir = tempfile::tempdir().unwrap();
        let keyless_era_json = serde_json::json!({
            "version": 1,
            "hosts": [host()],
            "selected_host": "legacy-1",
            "paired_servers": {
                "legacy-1": { "certificate_pem": "-----BEGIN CERTIFICATE-----\nabc\n-----END CERTIFICATE-----" }
            },
            "completed_imports": ["macos-m1"],
            "device_id": "device-keyless-era"
        });
        fs::write(
            dir.path().join("hosts.json"),
            serde_json::to_vec_pretty(&keyless_era_json).unwrap(),
        )
        .unwrap();

        let mut store = Store::open(dir.path()).unwrap();
        assert!(store.data().trusted_keys.is_empty());
        assert_eq!(store.data().device_id, "device-keyless-era");

        store
            .trust_host("EXAMPLE.local:022", "ssh-ed25519 BBBB host".into())
            .unwrap();
        let reopened = Store::open(dir.path()).unwrap();
        assert_eq!(
            reopened
                .data()
                .trusted_keys
                .get("example.local:22")
                .map(String::as_str),
            Some("ssh-ed25519 BBBB host")
        );
        assert_eq!(reopened.data().device_id, "device-keyless-era");

        store.forget_host("Example.LOCAL:22", "legacy-1").unwrap();
        let after_forget = Store::open(dir.path()).unwrap();
        assert!(after_forget.data().trusted_keys.is_empty());
        assert!(!after_forget.data().paired_servers.contains_key("legacy-1"));
        assert_eq!(after_forget.data().hosts.len(), 1);
        assert_eq!(after_forget.data().device_id, "device-keyless-era");
    }

    #[test]
    fn corrupt_data_is_never_replaced_by_an_empty_store() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("hosts.json"), b"{corrupt").unwrap();
        assert!(Store::open(dir.path()).is_err());
        assert_eq!(
            fs::read(dir.path().join("hosts.json")).unwrap(),
            b"{corrupt"
        );
    }

    #[test]
    fn buffered_documents_flush_the_final_partial_block_before_replace() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        for count in [1000, 2] {
            let rows = vec!["历史记录".repeat(25); count];
            store.write_document("history", &rows).unwrap();
            assert_eq!(
                fs::read(dir.path().join("history.json")).unwrap(),
                serde_json::to_vec(&rows).unwrap(),
            );
        }
    }

    #[test]
    fn public_documents_preserve_hosts_and_reject_path_traversal() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = Store::open(dir.path()).unwrap();
        store.import_legacy("m1", Some(host()), &[]).unwrap();
        let hosts = fs::read(dir.path().join("hosts.json")).unwrap();
        store
            .write_document("paused-processes", &BTreeMap::from([("agent", 123u64)]))
            .unwrap();
        let restored: BTreeMap<String, u64> =
            store.read_document("paused-processes").unwrap().unwrap();
        assert_eq!(restored["agent"], 123);
        assert_eq!(fs::read(dir.path().join("hosts.json")).unwrap(), hosts);
        assert!(matches!(
            store.read_document::<Data>("../hosts"),
            Err(StoreError::InvalidDocument)
        ));
        fs::write(dir.path().join("paused-processes.json"), b"bad").unwrap();
        assert!(
            store
                .read_document::<BTreeMap<String, u64>>("paused-processes")
                .is_err()
        );
        assert_eq!(
            fs::read(dir.path().join("paused-processes.json")).unwrap(),
            b"bad"
        );
    }
}
