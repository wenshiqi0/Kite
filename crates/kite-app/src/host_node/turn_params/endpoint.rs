//! On socket-activated hosts the proxy can outlive the accepting generation.
//! Publish a private socket, never a file containing the parameters. Replacing
//! the socket moves ownership to the last accepted message across generations.
use super::{Error, Result, Value};
use crate::host_node::read_json_bounded;
use std::{
    fs::{self, File},
    io::ErrorKind,
    os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    time::Duration,
};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    task::JoinHandle,
};

pub(super) struct Endpoint {
    path: PathBuf,
    inode: u64,
    server: JoinHandle<()>,
}

fn path(dir: &Path, pane: &str) -> PathBuf {
    dir.join(format!("t-{}", &kite_agent::fingerprint(pane)[..24]))
}

// Hold the directory lock only for the bind/unlink and inode check. The
// directory is the node's validated private socket directory, stable on upgrade.
fn locked(dir: &Path) -> Result<File> {
    let lock = File::open(dir)?;
    lock.lock()?;
    Ok(lock)
}

// Linux limits sockaddr_un paths to 107 bytes. A valid node socket may
// already use nearly all of that budget.
#[cfg(target_os = "linux")]
fn address(dir: &File, path: &Path) -> PathBuf {
    use std::os::fd::AsRawFd;
    PathBuf::from(format!("/proc/self/fd/{}", dir.as_raw_fd())).join(path.file_name().unwrap())
}
#[cfg(not(target_os = "linux"))]
fn address(_dir: &File, path: &Path) -> PathBuf {
    path.to_owned()
}

impl Endpoint {
    pub(super) fn publish(
        dir: &Path,
        pane: &str,
        thread: &str,
        params: Option<&Value>,
    ) -> Result<Option<Self>> {
        let path = path(dir, pane);
        let guard = locked(dir)?;
        let socket_exists = |name: &Path| -> Result<bool> {
            match fs::symlink_metadata(name) {
                Ok(meta) if meta.file_type().is_socket() => Ok(true),
                Ok(_) => Err(Error::Protocol("invalid turn endpoint")),
                Err(err) if err.kind() == ErrorKind::NotFound => Ok(false),
                Err(err) => Err(err.into()),
            }
        };
        let existing = socket_exists(&path)?;
        let Some(params) = params else {
            if existing {
                fs::remove_file(path)?;
            }
            return Ok(None);
        };
        let mut body = serde_json::to_vec(&(thread, params))?;
        body.push(b'\n');
        // Prepare the listener before switching names so concurrent readers
        // never see a missing socket between two configured messages.
        let next = dir.join("turn.pending");
        if socket_exists(&next)? {
            fs::remove_file(&next)?;
        }
        let listener = UnixListener::bind(address(&guard, &next))?;
        fs::set_permissions(&next, fs::Permissions::from_mode(0o600))?;
        let inode = fs::symlink_metadata(&next)?.ino();
        fs::rename(&next, &path)?;
        let server = tokio::spawn(async move {
            while let Ok((mut conn, _)) = listener.accept().await {
                let _ = tokio::time::timeout(Duration::from_secs(1), conn.write_all(&body)).await;
            }
        });
        Ok(Some(Self {
            path,
            inode,
            server,
        }))
    }

    pub(super) async fn read(dir: &Path, pane: &str, thread: &str) -> Result<Value> {
        let path = path(dir, pane);
        let dir = File::open(dir)?;
        let stream = match UnixStream::connect(address(&dir, &path)).await {
            Ok(stream) => stream,
            Err(err)
                if matches!(
                    err.kind(),
                    ErrorKind::NotFound | ErrorKind::ConnectionRefused
                ) =>
            {
                return Ok(Value::Null);
            }
            Err(err) => return Err(err.into()),
        };
        let mut reader = BufReader::new(stream);
        let response =
            tokio::time::timeout(Duration::from_secs(2), read_json_bounded(&mut reader, 8192))
                .await
                .map_err(|_| Error::Protocol("turn lookup timed out"))??;
        let (source, params): (String, Value) = serde_json::from_value(response)?;
        Ok(if source == thread {
            params
        } else {
            Value::Null
        })
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        self.server.abort();
        if let Some(dir) = self.path.parent()
            && let Ok(_guard) = locked(dir)
            && fs::symlink_metadata(&self.path)
                .is_ok_and(|m| m.file_type().is_socket() && m.ino() == self.inode)
        {
            let _ = fs::remove_file(&self.path);
        }
    }
}
