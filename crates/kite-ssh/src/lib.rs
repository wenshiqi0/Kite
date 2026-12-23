//! SSH client for kite with `kite-auth` keyless-first transport authentication
//! and strict `ssh-ed25519` public-key + host-fingerprint fallback.
//!
//! Peers authorized by [`AuthRegistry`] (`TailscaleIdentityProvider` by default)
//! attempt RFC 4252 `none` userauth first without requiring a pre-pinned host key.
//! If the peer is not authorized for `none` auth, or if the server rejects `none`
//! auth (for example, standard `sshd` over a Tailscale IP), kite strictly verifies
//! the server's presented host key against `trusted_host_key` before authenticating
//! with the client's `ssh-ed25519` private key.

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::net::IpAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};

pub use kite_auth::{AuthRegistry, LoopbackTestProvider, SshIdentityProvider, SshPeerContext};

use russh::client::{self, Handle};
use russh::keys::ssh_key::LineEnding;
use russh::keys::{
    Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate,
};
use russh::{ChannelId, ChannelMsg, Disconnect};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(15);
const MAX_EXEC_OUTPUT: usize = 4 * 1024 * 1024;
/// Independent hard deadline for background `CHANNEL_OPEN` confirmation tasks.
/// If the server never replies with `CHANNEL_OPEN_CONFIRMATION` or
/// `CHANNEL_OPEN_FAILURE`, the stuck SSH transport is poisoned and disconnected
/// rather than releasing permits on a live link.
const CHANNEL_OPEN_HARD_TIMEOUT: Duration = Duration::from_secs(60);
/// Eight ordinary sessions plus at most one subscription leave a slot
/// below OpenSSH's default limit of ten for server-side teardown.
const MAX_SESSION_CHANNELS: usize = 8;
/// Cap concurrent `open_command` (and session-fallback `open_tunnel`) streams
/// so long-lived streams cannot starve short `exec` calls (at least
/// `MAX_SESSION_CHANNELS - MAX_COMMAND_STREAMS = 2` session slots remain
/// dedicated to `exec`).
const MAX_COMMAND_STREAMS: usize = 6;
/// Cap concurrent persistent `open_persistent_command` streams (such as chat
/// proxies) at 4 so at least `MAX_COMMAND_STREAMS -
/// MAX_PERSISTENT_STREAM_CHANNELS = 2` command-stream slots always remain
/// physically reserved for short-lived `open_command` RPCs (`terminal-api`,
/// attachment/image transfers, and tunnel fallbacks), even while cancelled or
/// evicted persistent streams are still closing or stuck in background open.
const MAX_PERSISTENT_STREAM_CHANNELS: usize = 4;
/// Bounded wait when acquiring a persistent stream slot so normal LRU eviction
/// handoffs (~1 ms async close) succeed without spurious errors, while genuine
/// saturation fails fast with `SshError::PersistentStreamLimit` without
/// touching `stream_slots` or `session_slots`.
const PERSISTENT_STREAM_WAIT_TIMEOUT: Duration = Duration::from_secs(2);
/// Graceful disconnect wait window on hard channel-open timeout before tripping
/// the physical transport kill-switch.
const HARD_TIMEOUT_DISCONNECT_GRACE: Duration = Duration::from_secs(2);
/// Bound concurrent in-flight `direct-tcpip` channel opens so an unresponsive
/// peer cannot accumulate unbounded background open tasks.
const MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS: usize = 16;

/// An OpenSSH-encoded key pair and the fingerprint of its public half.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyPair {
    pub private_key_openssh: String,
    pub public_key_openssh: String,
    pub fingerprint: String,
}

/// Where to connect and as whom.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub host: String,
    pub port: u16,
    pub username: String,
}

/// Everything a finished exec channel produced.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ExecOutput {
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    /// `None` when the server closed the channel without reporting a status.
    pub exit_status: Option<u32>,
}

#[derive(Debug, thiserror::Error)]
pub enum SshError {
    #[error("host key {fingerprint} is not trusted yet")]
    UnknownHostKey {
        fingerprint: String,
        public_key: String,
    },
    #[error("host key changed: trusted {trusted}, server presented {presented}")]
    HostKeyChanged { trusted: String, presented: String },
    #[error("peer {host} ({peer_ip}) is not authorized by any configured kite-auth provider")]
    UnauthorizedPeer { host: String, peer_ip: IpAddr },
    #[error("server rejected authentication for {0}")]
    AuthRejected(String),
    #[error("server refused to run the command")]
    ExecRejected,
    #[error("too many active persistent SSH streams (limit {MAX_PERSISTENT_STREAM_CHANNELS})")]
    PersistentStreamLimit,
    #[error("command output exceeded the size limit")]
    OutputTooLarge,
    #[error("timed out while {0}")]
    Timeout(&'static str),
    #[error("invalid key: {0}")]
    InvalidKey(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Protocol(#[from] russh::Error),
}

/// Generates a new ed25519 key pair for this device.
pub fn generate_ed25519(comment: &str) -> Result<KeyPair, SshError> {
    let mut key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).map_err(invalid_key)?;
    key.set_comment(comment);
    describe(&key)
}

/// Re-derives the public half and fingerprint of a stored private key.
pub fn describe_private_key(private_key_openssh: &str) -> Result<KeyPair, SshError> {
    describe(&parse_private_key(private_key_openssh)?)
}

/// `SHA256:…` fingerprint of an OpenSSH public key line.
pub fn fingerprint_of(public_key_openssh: &str) -> Result<String, SshError> {
    Ok(fingerprint(&parse_public_key(public_key_openssh)?))
}

/// An authenticated SSH connection.
pub struct Session {
    handle: Arc<Handle<HostKeyHandler>>,
    host_key: PublicKey,
    channels: Arc<ChannelRegistry>,
    kill_switch: Arc<TransportKillSwitch>,
    persistent_stream_slots: Arc<Semaphore>,
    session_slots: Arc<Semaphore>,
    stream_slots: Arc<Semaphore>,
    direct_tcpip_open_slots: Arc<Semaphore>,
    channel_open_hard_timeout: Duration,
    persistent_stream_wait_timeout: Duration,
    hard_timeout_disconnect_grace: Duration,
    #[cfg(test)]
    channel_open_timeout_gate: Option<tokio::sync::watch::Receiver<bool>>,
}

impl Session {
    fn new(
        handle: Handle<HostKeyHandler>,
        host_key: PublicKey,
        channels: Arc<ChannelRegistry>,
        kill_switch: Arc<TransportKillSwitch>,
    ) -> Self {
        let persistent_stream_slots = Arc::clone(&channels.persistent_stream_slots);
        let session_slots = Arc::clone(&channels.session_slots);
        let stream_slots = Arc::clone(&channels.stream_slots);
        let direct_tcpip_open_slots = Arc::clone(&channels.direct_tcpip_open_slots);
        Self {
            handle: Arc::new(handle),
            host_key,
            channels,
            kill_switch,
            persistent_stream_slots,
            session_slots,
            stream_slots,
            direct_tcpip_open_slots,
            channel_open_hard_timeout: CHANNEL_OPEN_HARD_TIMEOUT,
            persistent_stream_wait_timeout: PERSISTENT_STREAM_WAIT_TIMEOUT,
            hard_timeout_disconnect_grace: HARD_TIMEOUT_DISCONNECT_GRACE,
            #[cfg(test)]
            channel_open_timeout_gate: None,
        }
    }

    #[cfg(test)]
    fn with_channel_open_hard_timeout(mut self, timeout: Duration) -> Self {
        self.channel_open_hard_timeout = timeout;
        self
    }

    #[cfg(test)]
    fn with_channel_open_timeout_gate(mut self, gate: tokio::sync::watch::Receiver<bool>) -> Self {
        self.channel_open_timeout_gate = Some(gate);
        self
    }

    #[cfg(test)]
    fn with_persistent_stream_wait_timeout(mut self, timeout: Duration) -> Self {
        self.persistent_stream_wait_timeout = timeout;
        self
    }

    #[cfg(test)]
    fn with_hard_timeout_disconnect_grace(mut self, grace: Duration) -> Self {
        self.hard_timeout_disconnect_grace = grace;
        self
    }

    #[cfg(test)]
    fn available_persistent_stream_permits(&self) -> usize {
        self.persistent_stream_slots.available_permits()
    }
    /// Connects using [`AuthRegistry::default`] for keyless-first auth, falling back
    /// to strict host-key verification against `trusted_host_key` and `private_key_openssh`
    /// public-key authentication when `none` auth is not permitted or rejected.
    pub async fn connect(
        target: &Target,
        private_key_openssh: &str,
        trusted_host_key: Option<&str>,
    ) -> Result<Self, SshError> {
        Self::connect_with_auth(
            target,
            &AuthRegistry::default(),
            private_key_openssh,
            trusted_host_key,
        )
        .await
    }

    /// Connects with an explicit [`AuthRegistry`] policy:
    /// - If `auth.allows_ssh_none_auth` is `true`, attempts RFC 4252 `none` auth first.
    ///   If accepted, returns immediately without requiring a pre-pinned host key.
    ///   If rejected, strictly verifies the server's presented host key against
    ///   `trusted_host_key` before attempting public-key authentication.
    /// - If `auth.allows_ssh_none_auth` is `false`, strictly verifies the host key
    ///   during the SSH handshake and authenticates directly with `private_key_openssh`.
    pub async fn connect_with_auth(
        target: &Target,
        auth: &AuthRegistry,
        private_key_openssh: &str,
        trusted_host_key: Option<&str>,
    ) -> Result<Self, SshError> {
        let key = parse_private_key(private_key_openssh)?;
        let trusted = trusted_host_key.map(parse_public_key).transpose()?;
        let config = client_config();

        let (socket, peer_ip) = connect_tcp(target, config.nodelay).await?;
        let peer_context = SshPeerContext {
            host: &target.host,
            port: target.port,
            peer_ip,
            username: &target.username,
        };
        let allows_none_auth = auth.allows_ssh_none_auth(&peer_context);

        let presented = Arc::new(Mutex::new(None));
        let allow_unpinned_host_key = Arc::new(AtomicBool::new(allows_none_auth));
        let channels = Arc::new(ChannelRegistry::new(
            MAX_SESSION_CHANNELS,
            MAX_COMMAND_STREAMS,
        ));
        let handler = HostKeyHandler {
            trusted: trusted.clone(),
            presented: presented.clone(),
            allow_unpinned_host_key: allow_unpinned_host_key.clone(),
            channels: Arc::clone(&channels),
        };

        let (stream, kill_switch) = abortable_tcp_stream(socket)?;
        let connecting = client::connect_stream(config, stream, handler);
        let mut handle = match tokio::time::timeout(CONNECT_TIMEOUT, connecting).await {
            Err(_) => return Err(SshError::Timeout("connecting")),
            Ok(Err(russh::Error::UnknownKey)) => {
                let presented = presented.lock().unwrap().take();
                return Err(host_key_error(trusted.as_ref(), presented));
            }
            Ok(result) => result?,
        };
        let host_key = presented
            .lock()
            .unwrap()
            .take()
            .ok_or(russh::Error::UnknownKey)?;

        if allows_none_auth {
            let auth_result = tokio::time::timeout(
                CONNECT_TIMEOUT,
                handle.authenticate_none(target.username.clone()),
            )
            .await
            .map_err(|_| SshError::Timeout("authenticating"))??;
            if auth_result.success() {
                return Ok(Self::new(handle, host_key, channels, kill_switch));
            }
            // Server rejected `none` auth (e.g. standard sshd on a Tailscale IP).
            // Enforce strict host-key verification before sending or signing with the client key.
            allow_unpinned_host_key.store(false, Ordering::SeqCst);
            if let Err(err) = verify_host_key(trusted.as_ref(), &host_key) {
                disconnect_quietly(&handle, Disconnect::HostKeyNotVerifiable).await;
                return Err(err);
            }
        } else if let Err(err) = verify_host_key(trusted.as_ref(), &host_key) {
            disconnect_quietly(&handle, Disconnect::HostKeyNotVerifiable).await;
            return Err(err);
        }

        let auth_result = tokio::time::timeout(CONNECT_TIMEOUT, async {
            let hash_alg = handle.best_supported_rsa_hash().await?.flatten();
            handle
                .authenticate_publickey(
                    target.username.clone(),
                    PrivateKeyWithHashAlg::new(Arc::new(key), hash_alg),
                )
                .await
        })
        .await
        .map_err(|_| SshError::Timeout("authenticating"))??;
        if !auth_result.success() {
            disconnect_quietly(&handle, Disconnect::ByApplication).await;
            return Err(SshError::AuthRejected(target.username.clone()));
        }

        Ok(Self::new(handle, host_key, channels, kill_switch))
    }

    /// Connects strictly via `kite-auth` keyless `none` authentication with no public-key
    /// fallback, rejecting unauthorized peers before starting the SSH handshake.
    pub async fn connect_keyless(target: &Target, auth: &AuthRegistry) -> Result<Self, SshError> {
        Self::connect_keyless_with_config(target, auth, client_config()).await
    }

    async fn connect_keyless_with_config(
        target: &Target,
        auth: &AuthRegistry,
        config: Arc<client::Config>,
    ) -> Result<Self, SshError> {
        let (socket, peer_ip) = connect_tcp(target, config.nodelay).await?;
        let peer_context = SshPeerContext {
            host: &target.host,
            port: target.port,
            peer_ip,
            username: &target.username,
        };
        if !auth.allows_ssh_none_auth(&peer_context) {
            return Err(SshError::UnauthorizedPeer {
                host: target.host.clone(),
                peer_ip,
            });
        }

        let presented = Arc::new(Mutex::new(None));
        let channels = Arc::new(ChannelRegistry::new(
            MAX_SESSION_CHANNELS,
            MAX_COMMAND_STREAMS,
        ));
        let handler = HostKeyHandler {
            trusted: None,
            presented: presented.clone(),
            allow_unpinned_host_key: Arc::new(AtomicBool::new(true)),
            channels: Arc::clone(&channels),
        };

        let (stream, kill_switch) = abortable_tcp_stream(socket)?;
        let connecting = client::connect_stream(config, stream, handler);
        let mut handle = tokio::time::timeout(CONNECT_TIMEOUT, connecting)
            .await
            .map_err(|_| SshError::Timeout("connecting"))??;
        let host_key = presented
            .lock()
            .unwrap()
            .take()
            .ok_or(russh::Error::UnknownKey)?;

        let auth_result = tokio::time::timeout(
            CONNECT_TIMEOUT,
            handle.authenticate_none(target.username.clone()),
        )
        .await
        .map_err(|_| SshError::Timeout("authenticating"))??;
        if !auth_result.success() {
            disconnect_quietly(&handle, Disconnect::ByApplication).await;
            return Err(SshError::AuthRejected(target.username.clone()));
        }

        Ok(Self::new(handle, host_key, channels, kill_switch))
    }

    /// The host key the server presented, as an OpenSSH public key line.
    pub fn host_key_openssh(&self) -> String {
        encode_public_key(&self.host_key)
    }

    pub fn host_key_fingerprint(&self) -> String {
        fingerprint(&self.host_key)
    }

    /// Runs `command` in a new exec channel, writes `stdin` and closes it, then
    /// collects output until the channel closes.
    pub async fn exec(&self, command: &str, stdin: &[u8]) -> Result<ExecOutput, SshError> {
        self.exec_with_timeout(command, stdin, Duration::from_secs(30))
            .await
    }

    pub async fn exec_with_timeout(
        &self,
        command: &str,
        stdin: &[u8],
        timeout: Duration,
    ) -> Result<ExecOutput, SshError> {
        tokio::time::timeout(timeout, self.exec_inner(command, stdin))
            .await
            .map_err(|_| SshError::Timeout("executing command"))?
    }

    async fn acquire_session_permit(&self, quota: ChannelQuota) -> Result<SessionPermit, SshError> {
        if self.is_closed() {
            return Err(russh::Error::Disconnect.into());
        }
        // Strict permit lock ordering:
        //   persistent_stream_slots (4) -> stream_slots (6) -> session_slots (8)
        let persistent = match quota {
            ChannelQuota::PersistentStream => {
                match tokio::time::timeout(
                    self.persistent_stream_wait_timeout,
                    acquire_semaphore_permit(&self.persistent_stream_slots, &self.channels),
                )
                .await
                {
                    Ok(Ok(permit)) => Some(permit),
                    Ok(Err(err)) => return Err(err.into()),
                    Err(_) => {
                        if self.is_closed() {
                            return Err(russh::Error::Disconnect.into());
                        }
                        return Err(SshError::PersistentStreamLimit);
                    }
                }
            }
            ChannelQuota::Exec | ChannelQuota::CommandStream | ChannelQuota::Subscription => None,
        };
        let stream = match quota {
            ChannelQuota::PersistentStream | ChannelQuota::CommandStream => {
                Some(acquire_semaphore_permit(&self.stream_slots, &self.channels).await?)
            }
            ChannelQuota::Exec | ChannelQuota::Subscription => None,
        };
        let slots = if matches!(quota, ChannelQuota::Subscription) {
            &self.channels.subscription_slot
        } else {
            &self.session_slots
        };
        let session = acquire_semaphore_permit(slots, &self.channels).await?;
        if self.is_closed() {
            return Err(russh::Error::Disconnect.into());
        }
        Ok(SessionPermit {
            _persistent: persistent,
            _stream: stream,
            _session: session,
        })
    }

    async fn acquire_direct_tcpip_open_permit(&self) -> Result<OwnedSemaphorePermit, SshError> {
        if self.is_closed() {
            return Err(russh::Error::Disconnect.into());
        }
        let permit =
            acquire_semaphore_permit(&self.direct_tcpip_open_slots, &self.channels).await?;
        if self.is_closed() {
            return Err(russh::Error::Disconnect.into());
        }
        Ok(permit)
    }

    async fn open_channel_guarded<F, Fut>(
        &self,
        permit: Option<SessionPermit>,
        open_permit: Option<OwnedSemaphorePermit>,
        open_fn: F,
    ) -> Result<ManagedChannel, SshError>
    where
        F: FnOnce(Arc<Handle<HostKeyHandler>>) -> Fut + Send + 'static,
        Fut: Future<Output = Result<russh::Channel<client::Msg>, russh::Error>> + Send + 'static,
    {
        let runtime = tokio::runtime::Handle::current();
        let handle = Arc::clone(&self.handle);
        let channels = Arc::clone(&self.channels);
        let kill_switch = Arc::clone(&self.kill_switch);
        let hard_timeout = self.channel_open_hard_timeout;
        let disconnect_grace = self.hard_timeout_disconnect_grace;
        #[cfg(test)]
        let timeout_gate = self.channel_open_timeout_gate.clone();
        let lease = ChannelLease::new(permit);
        let open_guard = OpenRegistrationGuard::begin(Arc::clone(&channels));
        let (tx, rx) = tokio::sync::oneshot::channel();

        // Run channel open in an uncancellable task bounded by an independent
        // hard deadline so dropping/timing out the caller future while awaiting
        // `CHANNEL_OPEN_CONFIRMATION` still receives the confirmed channel,
        // sends `SSH_MSG_CHANNEL_CLOSE`, and only then releases permits. If the
        // server never confirms before `hard_timeout`, poison, disconnect, and
        // physically kill the stuck SSH transport instead of releasing permits
        // on a live link.
        let task_runtime = runtime.clone();
        runtime.spawn(async move {
            let _open_permit = open_permit;
            if tx.is_closed() || channels.is_disconnected() {
                drop(open_guard);
                lease.release();
                return;
            }
            let open_outcome = {
                #[cfg(not(test))]
                {
                    tokio::time::timeout(hard_timeout, open_fn(Arc::clone(&handle))).await
                }
                #[cfg(test)]
                {
                    let deadline = async move {
                        if let Some(mut gate) = timeout_gate {
                            let _ = gate.wait_for(|released| *released).await;
                        }
                        if !hard_timeout.is_zero() {
                            tokio::time::sleep(hard_timeout).await;
                        }
                    };
                    tokio::select! {
                        res = open_fn(Arc::clone(&handle)) => Ok(res),
                        () = deadline => Err(()),
                    }
                }
            };
            match open_outcome {
                Ok(Ok(channel)) => {
                    let managed = ManagedChannel::new(
                        channel,
                        open_guard,
                        Arc::clone(&channels),
                        lease,
                        task_runtime,
                    );
                    if channels.is_disconnected() {
                        managed.close().await;
                        let _ = tx.send(Err(russh::Error::Disconnect));
                    } else if let Err(Ok(abandoned)) = tx.send(Ok(managed)) {
                        abandoned.close().await;
                    }
                }
                Ok(Err(err)) => {
                    drop(open_guard);
                    lease.release();
                    let _ = tx.send(Err(err));
                }
                Err(_) => {
                    log::warn!(
                        "SSH channel open exceeded hard deadline ({hard_timeout:?}); disconnecting stuck session"
                    );
                    drop(open_guard);
                    channels.on_disconnected();
                    match tokio::time::timeout(
                        disconnect_grace,
                        handle.disconnect(Disconnect::ByApplication, "channel open timed out", ""),
                    )
                    .await
                    {
                        Ok(Ok(())) => {}
                        Ok(Err(err)) => {
                            log::warn!(
                                "SSH hard-timeout disconnect failed: {err}; tripping transport kill switch"
                            );
                        }
                        Err(_) => {
                            log::warn!(
                                "SSH hard-timeout disconnect timed out after {disconnect_grace:?}; tripping transport kill switch"
                            );
                        }
                    }
                    kill_switch.kill();
                    lease.release();
                    let _ = tx.send(Err(russh::Error::Disconnect));
                }
            }
        });

        match rx.await {
            Ok(Ok(managed)) => {
                if self.channels.is_disconnected() {
                    managed.close().await;
                    return Err(russh::Error::Disconnect.into());
                }
                Ok(managed)
            }
            Ok(Err(err)) => Err(err.into()),
            Err(_) => Err(russh::Error::Disconnect.into()),
        }
    }

    async fn exec_inner(&self, command: &str, stdin: &[u8]) -> Result<ExecOutput, SshError> {
        let permit = self.acquire_session_permit(ChannelQuota::Exec).await?;
        let mut channel = self
            .open_channel_guarded(Some(permit), None, |handle| async move {
                handle.channel_open_session().await
            })
            .await?;

        if let Err(err) = channel.channel().exec(true, command).await {
            channel.close().await;
            return Err(err.into());
        }
        if !stdin.is_empty()
            && let Err(err) = channel.channel().data_bytes(stdin.to_vec()).await
        {
            channel.close().await;
            return Err(err.into());
        }
        if let Err(err) = channel.channel().eof().await {
            channel.close().await;
            return Err(err.into());
        }

        let mut output = ExecOutput::default();
        let mut saw_remote_close = false;
        while let Some(msg) = channel.channel_mut().wait().await {
            match msg {
                ChannelMsg::Data { data } => output.stdout.extend_from_slice(&data),
                ChannelMsg::ExtendedData { data, ext: 1 } => output.stderr.extend_from_slice(&data),
                ChannelMsg::ExitStatus { exit_status } => output.exit_status = Some(exit_status),
                ChannelMsg::Failure => {
                    channel.close().await;
                    return Err(SshError::ExecRejected);
                }
                ChannelMsg::Close => {
                    saw_remote_close = true;
                }
                _ => {}
            }
            if output.stdout.len() + output.stderr.len() > MAX_EXEC_OUTPUT {
                channel.close().await;
                return Err(SshError::OutputTooLarge);
            }
        }
        if saw_remote_close {
            channel.finish_after_remote_close();
        } else {
            channel.close().await;
        }
        Ok(output)
    }

    pub fn is_closed(&self) -> bool {
        self.handle.is_closed() || self.channels.is_disconnected()
    }

    pub async fn open_command(&self, command: &str) -> Result<ByteStream, SshError> {
        tokio::time::timeout(
            CONNECT_TIMEOUT,
            self.open_command_inner(command, ChannelQuota::CommandStream),
        )
        .await
        .map_err(|_| SshError::Timeout("opening command channel"))?
    }

    /// Opens a long-lived command stream (e.g. a persistent chat proxy) bounded
    /// by `MAX_PERSISTENT_STREAM_CHANNELS` (4) so short-lived `open_command`
    /// RPCs always retain at least 2 physically reserved stream slots.
    pub async fn open_persistent_command(&self, command: &str) -> Result<ByteStream, SshError> {
        tokio::time::timeout(
            CONNECT_TIMEOUT,
            self.open_command_inner(command, ChannelQuota::PersistentStream),
        )
        .await
        .map_err(|_| SshError::Timeout("opening command channel"))?
    }

    /// A single node subscription cannot occupy any of the four chat streams.
    pub async fn open_subscription(&self, command: &str) -> Result<ByteStream, SshError> {
        tokio::time::timeout(
            CONNECT_TIMEOUT,
            self.open_command_inner(command, ChannelQuota::Subscription),
        )
        .await
        .map_err(|_| SshError::Timeout("opening node subscription"))?
    }

    async fn open_command_inner(
        &self,
        command: &str,
        quota: ChannelQuota,
    ) -> Result<ByteStream, SshError> {
        let permit = self.acquire_session_permit(quota).await?;
        let channel = self
            .open_channel_guarded(Some(permit), None, |handle| async move {
                handle.channel_open_session().await
            })
            .await?;
        if let Err(err) = channel.channel().exec(true, command).await {
            channel.close().await;
            return Err(err.into());
        }
        Ok(channel.into_byte_stream())
    }

    pub async fn open_tunnel(&self, host: &str, port: u16) -> Result<ByteStream, SshError> {
        if host.is_empty()
            || host.len() > 253
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b':' | b'_'))
        {
            return Err(SshError::ExecRejected);
        }
        tokio::time::timeout(CONNECT_TIMEOUT, async {
            let open_permit = self.acquire_direct_tcpip_open_permit().await?;
            let host_owned = host.to_owned();
            let port_u32 = u32::from(port);
            match self
                .open_channel_guarded(None, Some(open_permit), move |handle| async move {
                    handle
                        .channel_open_direct_tcpip(host_owned, port_u32, "127.0.0.1", 0)
                        .await
                })
                .await
            {
                Ok(channel) => Ok(channel.into_byte_stream()),
                // Tailscale SSH disables `direct-tcpip` channels by default while allowing `exec`.
                Err(SshError::Protocol(russh::Error::ChannelOpenFailure(_))) => {
                    let cmd = tcp_bridge_command(host, port);
                    self.open_command_inner(&cmd, ChannelQuota::CommandStream)
                        .await
                }
                Err(err) => Err(err),
            }
        })
        .await
        .map_err(|_| SshError::Timeout("opening TCP channel"))?
    }

    pub async fn close(&self) -> Result<(), SshError> {
        tokio::time::timeout(
            Duration::from_secs(5),
            self.handle.disconnect(Disconnect::ByApplication, "", "en"),
        )
        .await
        .map_err(|_| SshError::Timeout("closing connection"))??;
        Ok(())
    }
}

#[derive(Clone, Copy)]
enum ChannelQuota {
    Exec,
    CommandStream,
    PersistentStream,
    Subscription,
}

/// Concurrency permits bounding active SSH session channels below OpenSSH's
/// default `MaxSessions 10`.
///
/// Field declaration order is load-bearing: Rust drops struct fields top to
/// bottom, so permits are released in strict reverse acquisition order
/// (`session_slots` -> `stream_slots` -> `persistent_stream_slots`). Releasing
/// `_persistent` last guarantees that a waiting persistent opener cannot wake
/// and grab one of the 2 reserved `stream_slots` before the departing
/// persistent stream has returned its own `stream_slots` permit.
struct SessionPermit {
    _session: OwnedSemaphorePermit,
    _stream: Option<OwnedSemaphorePermit>,
    _persistent: Option<OwnedSemaphorePermit>,
}

/// Shared ownership of a channel's concurrency permit and remote-close status.
///
/// Permits are released at most once: either when the server closes the channel
/// (`HostKeyHandler::channel_close`), when the SSH session disconnects
/// (`HostKeyHandler::disconnected`), or strictly after the client queues
/// `SSH_MSG_CHANNEL_CLOSE` on explicit close, cancellation, or drop.
struct ChannelLease {
    permit: Mutex<Option<SessionPermit>>,
    remote_closed: AtomicBool,
}

impl ChannelLease {
    fn new(permit: Option<SessionPermit>) -> Arc<Self> {
        Arc::new(Self {
            permit: Mutex::new(permit),
            remote_closed: AtomicBool::new(false),
        })
    }

    fn release(&self) {
        let permit = self
            .permit
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
        drop(permit);
    }

    fn mark_remote_closed(&self) {
        self.remote_closed.store(true, Ordering::Release);
        self.release();
    }

    fn is_remote_closed(&self) -> bool {
        self.remote_closed.load(Ordering::Acquire)
    }
}

async fn acquire_semaphore_permit(
    sem: &Arc<Semaphore>,
    channels: &ChannelRegistry,
) -> Result<OwnedSemaphorePermit, russh::Error> {
    #[cfg(not(test))]
    {
        let _ = channels;
        Arc::clone(sem)
            .acquire_owned()
            .await
            .map_err(|_| russh::Error::Disconnect)
    }
    #[cfg(test)]
    {
        struct PendingWaiterGuard<'a> {
            channels: &'a ChannelRegistry,
            active: bool,
        }
        impl Drop for PendingWaiterGuard<'_> {
            fn drop(&mut self) {
                if self.active {
                    self.channels.dec_pending_waiters();
                }
            }
        }

        let mut fut = Box::pin(Arc::clone(sem).acquire_owned());
        let mut guard = PendingWaiterGuard {
            channels,
            active: false,
        };
        // Register as a parked waiter only after `AcquireOwned::poll` returns
        // `Pending` (meaning Tokio has enqueued this task in `sem`'s waitlist).
        std::future::poll_fn(|cx| match fut.as_mut().poll(cx) {
            Poll::Ready(res) => Poll::Ready(res),
            Poll::Pending => {
                if !guard.active {
                    guard.active = true;
                    guard.channels.inc_pending_waiters();
                }
                Poll::Pending
            }
        })
        .await
        .map_err(|_| russh::Error::Disconnect)
    }
}

#[derive(Default)]
struct ChannelRegistryState {
    leases: HashMap<ChannelId, Arc<ChannelLease>>,
    early_closed: HashSet<ChannelId>,
    in_flight_opens: usize,
    disconnected: bool,
}

struct ChannelRegistry {
    state: Mutex<ChannelRegistryState>,
    disconnected: AtomicBool,
    subscription_slot: Arc<Semaphore>,
    persistent_stream_slots: Arc<Semaphore>,
    session_slots: Arc<Semaphore>,
    stream_slots: Arc<Semaphore>,
    direct_tcpip_open_slots: Arc<Semaphore>,
    #[cfg(test)]
    pending_waiters: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    test_notify: tokio::sync::Notify,
}

impl ChannelRegistry {
    fn new(max_sessions: usize, max_streams: usize) -> Self {
        Self {
            state: Mutex::new(ChannelRegistryState::default()),
            disconnected: AtomicBool::new(false),
            subscription_slot: Arc::new(Semaphore::new(1)),
            persistent_stream_slots: Arc::new(Semaphore::new(MAX_PERSISTENT_STREAM_CHANNELS)),
            session_slots: Arc::new(Semaphore::new(max_sessions)),
            stream_slots: Arc::new(Semaphore::new(max_streams)),
            direct_tcpip_open_slots: Arc::new(Semaphore::new(MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS)),
            #[cfg(test)]
            pending_waiters: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            test_notify: tokio::sync::Notify::new(),
        }
    }

    fn is_disconnected(&self) -> bool {
        self.disconnected.load(Ordering::Acquire)
    }

    #[cfg(test)]
    fn in_flight_opens(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .in_flight_opens
    }

    #[cfg(test)]
    fn inc_pending_waiters(&self) {
        self.pending_waiters.fetch_add(1, Ordering::SeqCst);
        self.test_notify.notify_waiters();
    }

    #[cfg(test)]
    fn dec_pending_waiters(&self) {
        self.pending_waiters.fetch_sub(1, Ordering::SeqCst);
        self.test_notify.notify_waiters();
    }

    #[cfg(test)]
    async fn wait_for_pending_waiters(&self, expected: usize) {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let notified = self.test_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.pending_waiters.load(Ordering::SeqCst) >= expected {
                    return;
                }
                notified.await;
            }
        })
        .await
        .expect("timed out waiting for semaphore waiters to park");
    }

    #[cfg(test)]
    async fn wait_for_in_flight_opens(&self, expected: usize) {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let notified = self.test_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.in_flight_opens() == expected {
                    return;
                }
                notified.await;
            }
        })
        .await
        .expect("timed out waiting for expected in_flight_opens count");
    }

    fn begin_open(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.in_flight_opens = state.in_flight_opens.saturating_add(1);
        #[cfg(test)]
        self.test_notify.notify_waiters();
    }

    fn abort_open(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.in_flight_opens = state.in_flight_opens.saturating_sub(1);
        if state.in_flight_opens == 0 {
            state.early_closed.clear();
        }
        #[cfg(test)]
        self.test_notify.notify_waiters();
    }

    fn finish_open_and_register(&self, id: ChannelId, lease: Arc<ChannelLease>) {
        let already_closed = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            state.in_flight_opens = state.in_flight_opens.saturating_sub(1);
            let early_closed = state.early_closed.remove(&id);
            if state.in_flight_opens == 0 {
                state.early_closed.clear();
            }
            if state.disconnected || early_closed {
                true
            } else {
                state.leases.insert(id, Arc::clone(&lease));
                false
            }
        };
        #[cfg(test)]
        self.test_notify.notify_waiters();
        if already_closed {
            lease.mark_remote_closed();
        }
    }

    fn on_channel_close(&self, id: ChannelId) {
        let lease = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if let Some(lease) = state.leases.remove(&id) {
                Some(lease)
            } else {
                if !state.disconnected && state.in_flight_opens > 0 {
                    state.early_closed.insert(id);
                }
                None
            }
        };
        if let Some(lease) = lease {
            lease.mark_remote_closed();
        }
    }

    fn on_disconnected(&self) {
        let leases = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            state.disconnected = true;
            self.disconnected.store(true, Ordering::Release);
            state.early_closed.clear();
            std::mem::take(&mut state.leases)
        };
        self.subscription_slot.close();
        self.persistent_stream_slots.close();
        self.session_slots.close();
        self.stream_slots.close();
        self.direct_tcpip_open_slots.close();
        for (_, lease) in leases {
            lease.mark_remote_closed();
        }
    }

    fn unregister_and_release(&self, id: ChannelId, lease: &ChannelLease) {
        let removed = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            state.early_closed.remove(&id);
            state.leases.remove(&id)
        };
        drop(removed);
        lease.release();
    }
}

struct OpenRegistrationGuard {
    channels: Arc<ChannelRegistry>,
    active: bool,
}

impl OpenRegistrationGuard {
    fn begin(channels: Arc<ChannelRegistry>) -> Self {
        channels.begin_open();
        Self {
            channels,
            active: true,
        }
    }

    fn register(mut self, id: ChannelId, lease: Arc<ChannelLease>) {
        self.active = false;
        self.channels.finish_open_and_register(id, lease);
    }
}

impl Drop for OpenRegistrationGuard {
    fn drop(&mut self) {
        if self.active {
            self.channels.abort_open();
        }
    }
}

fn spawn_close_and_release<F>(
    runtime: &tokio::runtime::Handle,
    id: ChannelId,
    channels: Arc<ChannelRegistry>,
    lease: Arc<ChannelLease>,
    close_fut: F,
) where
    F: Future<Output = ()> + Send + 'static,
{
    if lease.is_remote_closed() {
        lease.release();
        return;
    }

    struct ReleaseOnAbort {
        id: ChannelId,
        channels: Arc<ChannelRegistry>,
        lease: Arc<ChannelLease>,
        armed: bool,
    }

    impl Drop for ReleaseOnAbort {
        fn drop(&mut self) {
            if self.armed {
                self.channels.unregister_and_release(self.id, &self.lease);
            }
        }
    }

    let mut guard = ReleaseOnAbort {
        id,
        channels,
        lease,
        armed: true,
    };
    runtime.spawn(async move {
        if !guard.lease.is_remote_closed() {
            close_fut.await;
        }
        guard.armed = false;
        guard
            .channels
            .unregister_and_release(guard.id, &guard.lease);
    });
}

/// RAII guard for a raw `russh::Channel<client::Msg>` and its permit lease.
///
/// If dropped without an explicit `close().await`, `finish_after_remote_close()`,
/// or handoff to `ByteStream`, sends `SSH_MSG_CHANNEL_CLOSE` on the captured
/// Tokio runtime handle and releases the permit only after close is queued.
struct ManagedChannel {
    channel: Option<russh::Channel<client::Msg>>,
    channels: Arc<ChannelRegistry>,
    lease: Arc<ChannelLease>,
    runtime: tokio::runtime::Handle,
}

impl ManagedChannel {
    fn new(
        channel: russh::Channel<client::Msg>,
        open_guard: OpenRegistrationGuard,
        channels: Arc<ChannelRegistry>,
        lease: Arc<ChannelLease>,
        runtime: tokio::runtime::Handle,
    ) -> Self {
        open_guard.register(channel.id(), Arc::clone(&lease));
        Self {
            channel: Some(channel),
            channels,
            lease,
            runtime,
        }
    }

    fn channel(&self) -> &russh::Channel<client::Msg> {
        self.channel
            .as_ref()
            .expect("ManagedChannel already closed or consumed")
    }

    fn channel_mut(&mut self) -> &mut russh::Channel<client::Msg> {
        self.channel
            .as_mut()
            .expect("ManagedChannel already closed or consumed")
    }

    /// Cancel-safe explicit close: keeps `self.channel` armed across the
    /// `.await` so dropping this future mid-close still triggers `Drop`.
    async fn close(mut self) {
        if let Some(channel) = self.channel.as_ref() {
            let id = channel.id();
            if !self.lease.is_remote_closed() {
                let _ = channel.close().await;
            }
            self.channel = None;
            self.channels.unregister_and_release(id, &self.lease);
        }
    }

    /// Disarms close-on-drop after observing `ChannelMsg::Close` from the
    /// server (russh already queued reciprocal `SSH_MSG_CHANNEL_CLOSE` and
    /// invokes `HostKeyHandler::channel_close` to clean up the registry entry).
    fn finish_after_remote_close(mut self) {
        self.channel = None;
        self.lease.release();
    }

    fn into_byte_stream(mut self) -> ByteStream {
        let channel = self
            .channel
            .take()
            .expect("ManagedChannel already closed or consumed");
        let id = channel.id();
        let (read_half, write_half) = channel.split();
        let writer = Box::pin(write_half.make_writer());
        ByteStream {
            read_state: ReadState::Idle(read_half),
            read_buf: None,
            writer: Some(writer),
            close_guard: Some(StreamCloseGuard {
                id,
                write_half: Some(write_half),
                channels: Arc::clone(&self.channels),
                lease: Arc::clone(&self.lease),
                runtime: self.runtime.clone(),
            }),
        }
    }
}

impl Drop for ManagedChannel {
    fn drop(&mut self) {
        if let Some(channel) = self.channel.take() {
            let id = channel.id();
            spawn_close_and_release(
                &self.runtime,
                id,
                Arc::clone(&self.channels),
                Arc::clone(&self.lease),
                async move {
                    let _ = channel.close().await;
                },
            );
        }
    }
}

struct StreamCloseGuard {
    id: ChannelId,
    write_half: Option<russh::ChannelWriteHalf<client::Msg>>,
    channels: Arc<ChannelRegistry>,
    lease: Arc<ChannelLease>,
    runtime: tokio::runtime::Handle,
}

impl Drop for StreamCloseGuard {
    fn drop(&mut self) {
        if let Some(write_half) = self.write_half.take() {
            spawn_close_and_release(
                &self.runtime,
                self.id,
                Arc::clone(&self.channels),
                Arc::clone(&self.lease),
                async move {
                    let _ = write_half.close().await;
                },
            );
        }
    }
}

enum ReadState {
    Idle(russh::ChannelReadHalf),
    Waiting(Pin<Box<dyn Future<Output = (russh::ChannelReadHalf, Option<ChannelMsg>)> + Send>>),
    Eof,
}

/// An owned SSH exec/direct-tcpip stream. Dropping it closes its channel and
/// releases its concurrency permits only after `SSH_MSG_CHANNEL_CLOSE` is queued.
pub struct ByteStream {
    read_state: ReadState,
    read_buf: Option<(ChannelMsg, usize)>,
    writer: Option<Pin<Box<dyn AsyncWrite + Send>>>,
    close_guard: Option<StreamCloseGuard>,
}

fn tcp_bridge_command(host: &str, port: u16) -> String {
    format!(
        "if command -v python3 >/dev/null 2>&1; then exec python3 -u -c 'import os,selectors,socket,sys;s=socket.create_connection((sys.argv[1],int(sys.argv[2])),10);s.setblocking(False);os.set_blocking(0,False);sel=selectors.DefaultSelector();sel.register(0,selectors.EVENT_READ);sel.register(s,selectors.EVENT_READ)\nwhile sel.get_map():\n for k,_ in sel.select():\n  if k.fd==0:\n   d=os.read(0,65536)\n   if not d:sel.unregister(0);s.shutdown(socket.SHUT_WR)\n   else:s.setblocking(True);s.sendall(d);s.setblocking(False)\n  else:\n   d=s.recv(65536)\n   if not d:sys.exit(0)\n   sys.stdout.buffer.write(d);sys.stdout.buffer.flush()' '{host}' '{port}'; else PATH=\"$HOME/.local/bin:/usr/local/bin:$PATH\" exec bun -e 'import{{connect}}from\"node:net\";const s=connect(Number(Bun.argv[3]),Bun.argv[2]);process.stdin.on(\"data\",d=>s.write(d));process.stdin.on(\"end\",()=>s.end());s.on(\"data\",d=>process.stdout.write(d));s.on(\"end\",()=>process.exit(0));s.on(\"error\",()=>process.exit(1));' -- '{host}' '{port}'; fi"
    )
}

impl AsyncRead for ByteStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if buf.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }

        loop {
            if let Some((ChannelMsg::Data { data }, mut idx)) = self.read_buf.take() {
                let readable = buf.remaining().min(data.len() - idx);
                buf.put_slice(&data[idx..idx + readable]);
                idx += readable;
                if idx < data.len() {
                    self.read_buf = Some((ChannelMsg::Data { data }, idx));
                }
                return Poll::Ready(Ok(()));
            }

            match &mut self.read_state {
                ReadState::Eof => return Poll::Ready(Ok(())),
                ReadState::Idle(_) => {
                    let ReadState::Idle(mut read_half) =
                        std::mem::replace(&mut self.read_state, ReadState::Eof)
                    else {
                        unreachable!()
                    };
                    self.read_state = ReadState::Waiting(Box::pin(async move {
                        let msg = read_half.wait().await;
                        (read_half, msg)
                    }));
                }
                ReadState::Waiting(fut) => {
                    let (read_half, msg) = match fut.as_mut().poll(cx) {
                        Poll::Pending => return Poll::Pending,
                        Poll::Ready(res) => res,
                    };
                    match msg {
                        Some(ChannelMsg::Data { data }) => {
                            self.read_state = ReadState::Idle(read_half);
                            if data.is_empty() {
                                continue;
                            }
                            self.read_buf = Some((ChannelMsg::Data { data }, 0));
                        }
                        Some(ChannelMsg::Eof | ChannelMsg::Close) | None => {
                            self.read_state = ReadState::Eof;
                            return Poll::Ready(Ok(()));
                        }
                        Some(ChannelMsg::Failure) => {
                            self.read_state = ReadState::Eof;
                            self.writer = None;
                            self.close_guard = None;
                            return Poll::Ready(Err(std::io::Error::other(SshError::ExecRejected)));
                        }
                        Some(_) => {
                            self.read_state = ReadState::Idle(read_half);
                        }
                    }
                }
            }
        }
    }
}

impl AsyncWrite for ByteStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let Some(writer) = self.writer.as_mut() else {
            return Poll::Ready(Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "channel closed",
            )));
        };
        writer.as_mut().poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let Some(writer) = self.writer.as_mut() else {
            return Poll::Ready(Ok(()));
        };
        writer.as_mut().poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        let Some(writer) = self.writer.as_mut() else {
            return Poll::Ready(Ok(()));
        };
        writer.as_mut().poll_shutdown(cx)
    }
}

#[derive(Default)]
struct KillSwitchState {
    read: Option<std::task::Waker>,
    write: Option<std::task::Waker>,
    /// Optional OS-level transport shutdown hook (e.g. cloned
    /// `std::net::TcpStream::shutdown(Shutdown::Both)`), cleared in
    /// `AbortableStream::drop` so normal teardown leaks no duplicated FDs.
    on_kill: Option<Box<dyn FnOnce() + Send>>,
}

/// Physical transport kill-switch for `AbortableStream`.
///
/// Untouched during normal operation and graceful `Session::close()`. Tripped
/// only when a hard channel-open deadline poisons the session: invokes any
/// OS-level shutdown callback (terminating TCP immediately even if `russh`'s
/// event loop is wedged on an internal MPSC `chan.send().await` and never
/// re-polls `AbortableStream`) and wakes read/write wakers so `AbortableStream`
/// observes `BrokenPipe` and drops its underlying stream.
#[derive(Default)]
struct TransportKillSwitch {
    killed: AtomicBool,
    state: Mutex<KillSwitchState>,
    #[cfg(test)]
    bytes_read: std::sync::atomic::AtomicUsize,
    #[cfg(test)]
    read_notify: tokio::sync::Notify,
}

impl TransportKillSwitch {
    fn with_on_kill(on_kill: impl FnOnce() + Send + 'static) -> Self {
        Self {
            killed: AtomicBool::new(false),
            state: Mutex::new(KillSwitchState {
                read: None,
                write: None,
                on_kill: Some(Box::new(on_kill)),
            }),
            #[cfg(test)]
            bytes_read: std::sync::atomic::AtomicUsize::new(0),
            #[cfg(test)]
            read_notify: tokio::sync::Notify::new(),
        }
    }

    #[cfg(test)]
    fn record_bytes_read(&self, count: usize) {
        self.bytes_read.fetch_add(count, Ordering::SeqCst);
        self.read_notify.notify_waiters();
    }

    #[cfg(test)]
    fn bytes_read(&self) -> usize {
        self.bytes_read.load(Ordering::SeqCst)
    }

    #[cfg(test)]
    async fn wait_for_bytes_read(&self, min_bytes: usize) {
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let notified = self.read_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if self.bytes_read.load(Ordering::SeqCst) >= min_bytes {
                    return;
                }
                notified.await;
            }
        })
        .await
        .expect("timed out waiting for AbortableStream to read expected bytes");
    }

    fn is_killed(&self) -> bool {
        self.killed.load(Ordering::Acquire)
    }

    fn clear_on_kill(&self) {
        let on_kill = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            state.on_kill.take()
        };
        drop(on_kill);
    }

    fn kill(&self) {
        let (read, write, on_kill) = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            self.killed.store(true, Ordering::SeqCst);
            (state.read.take(), state.write.take(), state.on_kill.take())
        };
        if let Some(on_kill) = on_kill {
            on_kill();
        }
        if let Some(waker) = read {
            waker.wake();
        }
        if let Some(waker) = write {
            waker.wake();
        }
    }

    fn register_read_and_check_killed(&self, waker: &std::task::Waker) -> bool {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.killed.load(Ordering::SeqCst) {
            return true;
        }
        state.read = Some(waker.clone());
        false
    }

    fn register_write_and_check_killed(&self, waker: &std::task::Waker) -> bool {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if self.killed.load(Ordering::SeqCst) {
            return true;
        }
        state.write = Some(waker.clone());
        false
    }
}

fn abortable_tcp_stream(
    socket: TcpStream,
) -> std::io::Result<(AbortableStream<TcpStream>, Arc<TransportKillSwitch>)> {
    let std_stream = socket.into_std()?;
    let shutdown_handle = std_stream.try_clone()?;
    let tokio_stream = TcpStream::from_std(std_stream)?;
    let kill_switch = Arc::new(TransportKillSwitch::with_on_kill(move || {
        let _ = shutdown_handle.shutdown(std::net::Shutdown::Both);
    }));
    Ok((
        AbortableStream::new(tokio_stream, Arc::clone(&kill_switch)),
        kill_switch,
    ))
}

struct AbortableStream<S> {
    inner: Option<S>,
    kill_switch: Arc<TransportKillSwitch>,
}

impl<S> AbortableStream<S> {
    fn new(inner: S, kill_switch: Arc<TransportKillSwitch>) -> Self {
        Self {
            inner: Some(inner),
            kill_switch,
        }
    }

    fn kill_error(&mut self) -> std::io::Error {
        self.inner = None;
        self.kill_switch.clear_on_kill();
        std::io::Error::new(std::io::ErrorKind::BrokenPipe, "SSH transport killed")
    }
}

impl<S> Drop for AbortableStream<S> {
    fn drop(&mut self) {
        self.kill_switch.clear_on_kill();
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for AbortableStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.kill_switch.is_killed() {
            return Poll::Ready(Err(self.kill_error()));
        }
        let Some(inner) = self.inner.as_mut() else {
            return Poll::Ready(Err(self.kill_error()));
        };
        #[cfg(test)]
        let before = buf.filled().len();
        match Pin::new(inner).poll_read(cx, buf) {
            Poll::Pending => {
                if self.kill_switch.register_read_and_check_killed(cx.waker()) {
                    Poll::Ready(Err(self.kill_error()))
                } else {
                    Poll::Pending
                }
            }
            Poll::Ready(Ok(())) => {
                #[cfg(test)]
                {
                    let delta = buf.filled().len().saturating_sub(before);
                    if delta > 0 {
                        self.kill_switch.record_bytes_read(delta);
                    }
                }
                Poll::Ready(Ok(()))
            }
            ready => ready,
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for AbortableStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if self.kill_switch.is_killed() {
            return Poll::Ready(Err(self.kill_error()));
        }
        let Some(inner) = self.inner.as_mut() else {
            return Poll::Ready(Err(self.kill_error()));
        };
        match Pin::new(inner).poll_write(cx, buf) {
            Poll::Pending => {
                if self.kill_switch.register_write_and_check_killed(cx.waker()) {
                    Poll::Ready(Err(self.kill_error()))
                } else {
                    Poll::Pending
                }
            }
            ready => ready,
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.kill_switch.is_killed() {
            return Poll::Ready(Err(self.kill_error()));
        }
        let Some(inner) = self.inner.as_mut() else {
            return Poll::Ready(Err(self.kill_error()));
        };
        match Pin::new(inner).poll_flush(cx) {
            Poll::Pending => {
                if self.kill_switch.register_write_and_check_killed(cx.waker()) {
                    Poll::Ready(Err(self.kill_error()))
                } else {
                    Poll::Pending
                }
            }
            ready => ready,
        }
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        if self.kill_switch.is_killed() {
            return Poll::Ready(Err(self.kill_error()));
        }
        let Some(inner) = self.inner.as_mut() else {
            return Poll::Ready(Err(self.kill_error()));
        };
        match Pin::new(inner).poll_shutdown(cx) {
            Poll::Pending => {
                if self.kill_switch.register_write_and_check_killed(cx.waker()) {
                    Poll::Ready(Err(self.kill_error()))
                } else {
                    Poll::Pending
                }
            }
            ready => ready,
        }
    }
}

fn client_config() -> Arc<client::Config> {
    Arc::new(client::Config {
        keepalive_interval: Some(KEEPALIVE_INTERVAL),
        keepalive_max: 3,
        nodelay: true,
        ..Default::default()
    })
}

async fn connect_tcp(target: &Target, nodelay: bool) -> Result<(TcpStream, IpAddr), SshError> {
    let socket = tokio::time::timeout(
        CONNECT_TIMEOUT,
        TcpStream::connect((target.host.as_str(), target.port)),
    )
    .await
    .map_err(|_| SshError::Timeout("connecting"))??;
    let peer_ip = socket.peer_addr()?.ip();
    if nodelay {
        let _ = socket.set_nodelay(true);
    }
    Ok((socket, peer_ip))
}

async fn disconnect_quietly(handle: &Handle<HostKeyHandler>, reason: Disconnect) {
    let _ = tokio::time::timeout(Duration::from_secs(2), handle.disconnect(reason, "", "en")).await;
}

/// Records the presented host key and enforces strict host-key verification
/// unless `allow_unpinned_host_key` is active for transport-authenticated `none` auth.
struct HostKeyHandler {
    trusted: Option<PublicKey>,
    presented: Arc<Mutex<Option<PublicKey>>>,
    allow_unpinned_host_key: Arc<AtomicBool>,
    channels: Arc<ChannelRegistry>,
}

impl client::Handler for HostKeyHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let key = match server_public_key {
            PublicKeyOrCertificate::PublicKey { key, .. } => key.clone(),
            PublicKeyOrCertificate::Certificate(cert) => PublicKey::from(cert.public_key().clone()),
        };
        let accepted = if self.allow_unpinned_host_key.load(Ordering::SeqCst) {
            true
        } else {
            self.trusted
                .as_ref()
                .is_some_and(|trusted| trusted.key_data() == key.key_data())
        };
        *self.presented.lock().unwrap() = Some(key);
        Ok(accepted)
    }

    async fn channel_close(
        &mut self,
        channel: ChannelId,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.channels.on_channel_close(channel);
        Ok(())
    }

    async fn disconnected(
        &mut self,
        reason: client::DisconnectReason<Self::Error>,
    ) -> Result<(), Self::Error> {
        self.channels.on_disconnected();
        match reason {
            client::DisconnectReason::ReceivedDisconnect(_) => Ok(()),
            client::DisconnectReason::Error(err) => Err(err),
        }
    }
}

impl Drop for HostKeyHandler {
    fn drop(&mut self) {
        // `russh` executes `stream_write.shutdown().await?` before invoking
        // `Handler::disconnected`, so an ENOTCONN/ECONNRESET shutdown error
        // (common on macOS/BSD sockets and TCP RST) drops the handler without
        // calling `disconnected`. Cleaning up in `Drop` guarantees permits and
        // blocked waiters are always released on transport teardown.
        self.channels.on_disconnected();
    }
}

fn verify_host_key(trusted: Option<&PublicKey>, presented: &PublicKey) -> Result<(), SshError> {
    match trusted {
        Some(trusted) if trusted.key_data() == presented.key_data() => Ok(()),
        Some(trusted) => Err(SshError::HostKeyChanged {
            trusted: fingerprint(trusted),
            presented: fingerprint(presented),
        }),
        None => Err(SshError::UnknownHostKey {
            fingerprint: fingerprint(presented),
            public_key: encode_public_key(presented),
        }),
    }
}

fn host_key_error(trusted: Option<&PublicKey>, presented: Option<PublicKey>) -> SshError {
    let Some(presented) = presented else {
        return russh::Error::UnknownKey.into();
    };
    match verify_host_key(trusted, &presented) {
        Err(err) => err,
        Ok(()) => russh::Error::UnknownKey.into(),
    }
}

fn describe(key: &PrivateKey) -> Result<KeyPair, SshError> {
    Ok(KeyPair {
        private_key_openssh: key
            .to_openssh(LineEnding::LF)
            .map_err(invalid_key)?
            .to_string(),
        public_key_openssh: encode_public_key(key.public_key()),
        fingerprint: fingerprint(key.public_key()),
    })
}

fn parse_private_key(openssh: &str) -> Result<PrivateKey, SshError> {
    PrivateKey::from_openssh(openssh).map_err(invalid_key)
}

fn parse_public_key(openssh: &str) -> Result<PublicKey, SshError> {
    PublicKey::from_openssh(openssh.trim()).map_err(invalid_key)
}

fn encode_public_key(key: &PublicKey) -> String {
    key.to_openssh()
        .expect("encoding an in-memory public key cannot fail")
}

fn fingerprint(key: &PublicKey) -> String {
    key.fingerprint(HashAlg::Sha256).to_string()
}

fn invalid_key(error: impl std::fmt::Display) -> SshError {
    SshError::InvalidKey(error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::{Algorithm, PrivateKey};
    use russh::server::{self, Auth, Msg, Session as ServerSession, VerifiedPublicKey};
    use russh::{Channel, ChannelId};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::net::TcpListener;

    #[derive(Clone)]
    struct MockSshHost {
        accept_none: bool,
        authorized_key: Option<PublicKey>,
        saw_none_auth: Arc<AtomicBool>,
        saw_publickey_auth: Arc<AtomicBool>,
    }

    impl server::Handler for MockSshHost {
        type Error = russh::Error;

        async fn auth_none(&mut self, _user: &str) -> Result<Auth, Self::Error> {
            self.saw_none_auth.store(true, Ordering::SeqCst);
            if self.accept_none {
                Ok(Auth::Accept)
            } else {
                Ok(Auth::reject())
            }
        }

        async fn auth_publickey(
            &mut self,
            _user: &str,
            key: VerifiedPublicKey<'_>,
        ) -> Result<Auth, Self::Error> {
            self.saw_publickey_auth.store(true, Ordering::SeqCst);
            let allowed = self
                .authorized_key
                .as_ref()
                .is_some_and(|authorized| authorized.key_data() == key.public_key.key_data());
            if allowed {
                Ok(Auth::Accept)
            } else {
                Ok(Auth::reject())
            }
        }

        async fn channel_open_session(
            &mut self,
            _channel: Channel<Msg>,
            reply: server::ChannelOpenHandle,
            _session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let _ = reply.accept().await;
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let handle = session.handle();
            let payload = data.to_vec();
            tokio::spawn(async move {
                let _ = handle.data(channel, payload).await;
                let _ = handle.exit_status_request(channel, 0).await;
                let _ = handle.eof(channel).await;
                let _ = handle.close(channel).await;
            });
            Ok(())
        }
    }

    struct MockHostHandle {
        target: Target,
        host_key_openssh: String,
        host_key_fingerprint: String,
        saw_none_auth: Arc<AtomicBool>,
        saw_publickey_auth: Arc<AtomicBool>,
    }

    async fn spawn_mock_host(
        accept_none: bool,
        authorized_key: Option<PublicKey>,
    ) -> MockHostHandle {
        let saw_none_auth = Arc::new(AtomicBool::new(false));
        let saw_publickey_auth = Arc::new(AtomicBool::new(false));
        let handler = MockSshHost {
            accept_none,
            authorized_key,
            saw_none_auth: saw_none_auth.clone(),
            saw_publickey_auth: saw_publickey_auth.clone(),
        };
        let host_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
        let host_key_openssh = encode_public_key(host_key.public_key());
        let host_key_fingerprint = fingerprint(host_key.public_key());
        let config = Arc::new(server::Config {
            keys: vec![host_key],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        });
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let h = handler.clone();
                let cfg = config.clone();
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(cfg, socket, h).await {
                        let _ = session.await;
                    }
                });
            }
        });
        MockHostHandle {
            target: Target {
                host: "127.0.0.1".into(),
                port,
                username: "kite".into(),
            },
            host_key_openssh,
            host_key_fingerprint,
            saw_none_auth,
            saw_publickey_auth,
        }
    }

    #[test]
    fn keypair_generation_description_and_fingerprint_round_trip() {
        let pair = generate_ed25519("kite-test-device").unwrap();
        let described = describe_private_key(&pair.private_key_openssh).unwrap();
        assert_eq!(described.public_key_openssh, pair.public_key_openssh);
        assert_eq!(described.fingerprint, pair.fingerprint);
        assert_eq!(
            fingerprint_of(&pair.public_key_openssh).unwrap(),
            pair.fingerprint
        );
        assert!(matches!(
            describe_private_key("not-a-valid-key"),
            Err(SshError::InvalidKey(_))
        ));
        assert!(matches!(
            fingerprint_of("not-a-valid-public-key"),
            Err(SshError::InvalidKey(_))
        ));
    }

    #[tokio::test]
    async fn authorized_peer_authenticates_keyless_without_pre_pinned_host_key() {
        let client_key = generate_ed25519("kite-test").unwrap();
        let host = spawn_mock_host(true, None).await;
        let auth = AuthRegistry::loopback_for_test();

        let session =
            Session::connect_with_auth(&host.target, &auth, &client_key.private_key_openssh, None)
                .await
                .expect("authorized peer accepting none must succeed without trusted_host_key");
        assert!(host.saw_none_auth.load(Ordering::SeqCst));
        assert!(!host.saw_publickey_auth.load(Ordering::SeqCst));
        assert_eq!(session.host_key_fingerprint(), host.host_key_fingerprint);
        assert_eq!(session.host_key_openssh(), host.host_key_openssh);

        let out = session.exec("echo keyless", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo keyless");
        assert_eq!(out.exit_status, Some(0));
    }

    #[tokio::test]
    async fn authorized_peer_rejecting_none_enforces_host_key_before_publickey_fallback() {
        let client_key = generate_ed25519("kite-test").unwrap();
        let authorized_pub = parse_public_key(&client_key.public_key_openssh).unwrap();
        let host = spawn_mock_host(false, Some(authorized_pub)).await;
        let auth = AuthRegistry::loopback_for_test();

        // 1. Untrusted host key must fail with UnknownHostKey before any public-key auth attempt.
        let err =
            Session::connect_with_auth(&host.target, &auth, &client_key.private_key_openssh, None)
                .await
                .err()
                .expect("fallback must reject untrusted host key");
        assert!(host.saw_none_auth.load(Ordering::SeqCst));
        assert!(
            !host.saw_publickey_auth.load(Ordering::SeqCst),
            "client must not send public-key auth to an untrusted host"
        );
        let presented_public_key = match err {
            SshError::UnknownHostKey {
                fingerprint,
                public_key,
            } => {
                assert_eq!(fingerprint, host.host_key_fingerprint);
                public_key
            }
            other => panic!("expected UnknownHostKey, got {other:?}"),
        };

        // 2. Changed host key must fail with HostKeyChanged before any public-key auth attempt.
        let stale = generate_ed25519("stale-host").unwrap();
        let err = Session::connect_with_auth(
            &host.target,
            &auth,
            &client_key.private_key_openssh,
            Some(&stale.public_key_openssh),
        )
        .await
        .err()
        .expect("fallback must reject changed host key");
        assert!(
            !host.saw_publickey_auth.load(Ordering::SeqCst),
            "client must not send public-key auth when host key changed"
        );
        assert!(matches!(
            err,
            SshError::HostKeyChanged { ref trusted, ref presented }
                if trusted == &stale.fingerprint && presented == &host.host_key_fingerprint
        ));

        // 3. Once trusted, fallback authenticates via publickey and runs commands.
        let session = Session::connect_with_auth(
            &host.target,
            &auth,
            &client_key.private_key_openssh,
            Some(&presented_public_key),
        )
        .await
        .expect("trusted fallback should authenticate via publickey");
        assert!(host.saw_publickey_auth.load(Ordering::SeqCst));
        assert_eq!(session.host_key_fingerprint(), host.host_key_fingerprint);
        let out = session.exec("echo fallback", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo fallback");
        assert_eq!(out.exit_status, Some(0));

        // 4. Trusted host with unauthorized client key reports AuthRejected.
        let wrong_client = generate_ed25519("wrong-client").unwrap();
        let err = Session::connect_with_auth(
            &host.target,
            &auth,
            &wrong_client.private_key_openssh,
            Some(&presented_public_key),
        )
        .await
        .err()
        .expect("unauthorized client key must fail");
        assert!(matches!(err, SshError::AuthRejected(ref user) if user == "kite"));
    }

    #[tokio::test]
    async fn non_kite_auth_peer_uses_strict_host_key_and_publickey_without_unauthorized_peer() {
        let client_key = generate_ed25519("kite-lan").unwrap();
        let authorized_pub = parse_public_key(&client_key.public_key_openssh).unwrap();
        // Server accepts auth_none, yet default AuthRegistry does not authorize 127.0.0.1 for none.
        let host = spawn_mock_host(true, Some(authorized_pub)).await;

        // Untrusted host key is rejected during handshake (never tries auth_none or auth_publickey).
        let err = Session::connect(&host.target, &client_key.private_key_openssh, None)
            .await
            .err()
            .expect("non-kite-auth peer must require trusted host key");
        assert!(
            matches!(
                err,
                SshError::UnknownHostKey { ref fingerprint, .. }
                    if fingerprint == &host.host_key_fingerprint
            ),
            "expected UnknownHostKey (not UnauthorizedPeer), got {err:?}"
        );
        assert!(!host.saw_none_auth.load(Ordering::SeqCst));
        assert!(!host.saw_publickey_auth.load(Ordering::SeqCst));

        // Stale host key is rejected during handshake with HostKeyChanged.
        let stale = generate_ed25519("old-lan-host").unwrap();
        let err = Session::connect(
            &host.target,
            &client_key.private_key_openssh,
            Some(&stale.public_key_openssh),
        )
        .await
        .err()
        .expect("stale host key must fail with HostKeyChanged");
        assert!(matches!(err, SshError::HostKeyChanged { .. }));
        assert!(!host.saw_none_auth.load(Ordering::SeqCst));
        assert!(!host.saw_publickey_auth.load(Ordering::SeqCst));

        // Trusted host key authenticates directly via ssh-ed25519 without sending none auth.
        let session = Session::connect(
            &host.target,
            &client_key.private_key_openssh,
            Some(&host.host_key_openssh),
        )
        .await
        .expect("trusted non-kite-auth peer should authenticate via publickey");
        assert!(!host.saw_none_auth.load(Ordering::SeqCst));
        assert!(host.saw_publickey_auth.load(Ordering::SeqCst));
        let out = session.exec("echo pubkey", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo pubkey");
        assert_eq!(out.exit_status, Some(0));
    }

    #[tokio::test]
    async fn connect_keyless_rejects_unauthorized_peers_before_handshake_and_none_rejections() {
        let host_accept = spawn_mock_host(true, None).await;

        let err = Session::connect_keyless(&host_accept.target, &AuthRegistry::default())
            .await
            .err()
            .expect("default registry must reject 127.0.0.1 in connect_keyless");
        assert!(matches!(
            err,
            SshError::UnauthorizedPeer { ref host, peer_ip }
                if host == "127.0.0.1" && peer_ip.is_loopback()
        ));
        assert!(!host_accept.saw_none_auth.load(Ordering::SeqCst));

        let err = Session::connect_keyless(&host_accept.target, &AuthRegistry::empty())
            .await
            .err()
            .expect("empty registry must reject all peers in connect_keyless");
        assert!(matches!(
            err,
            SshError::UnauthorizedPeer { ref host, peer_ip }
                if host == "127.0.0.1" && peer_ip.is_loopback()
        ));
        assert!(!host_accept.saw_none_auth.load(Ordering::SeqCst));

        let session =
            Session::connect_keyless(&host_accept.target, &AuthRegistry::loopback_for_test())
                .await
                .expect("loopback_for_test should authenticate via connect_keyless");
        assert!(host_accept.saw_none_auth.load(Ordering::SeqCst));
        let out = session.exec("echo ok", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo ok");

        let host_reject = spawn_mock_host(false, None).await;
        let err = Session::connect_keyless(&host_reject.target, &AuthRegistry::loopback_for_test())
            .await
            .err()
            .expect("server rejecting auth_none must return AuthRejected in connect_keyless");
        assert!(matches!(err, SshError::AuthRejected(ref user) if user == "kite"));
        assert!(host_reject.saw_none_auth.load(Ordering::SeqCst));
    }

    struct StrictServerState {
        max_sessions: usize,
        pause_session_open: AtomicBool,
        pause_direct_tcpip_open: AtomicBool,
        reject_direct_tcpip: AtomicBool,
        linger_zero: AtomicBool,
        active_sessions: Mutex<HashSet<ChannelId>>,
        active_direct_tcpip: Mutex<HashSet<ChannelId>>,
        peak_active_sessions: std::sync::atomic::AtomicUsize,
        rejected_opens: std::sync::atomic::AtomicUsize,
        exec_started: std::sync::atomic::AtomicUsize,
        disconnected_sessions: std::sync::atomic::AtomicUsize,
        flood_packets_sent: std::sync::atomic::AtomicUsize,
        pending_session_replies: Mutex<Vec<server::ChannelOpenHandle>>,
        pending_direct_tcpip_replies: Mutex<Vec<server::ChannelOpenHandle>>,
        open_exec_handles: Mutex<Vec<(ChannelId, server::Handle)>>,
        pending_barrier_execs: Mutex<Vec<(ChannelId, Vec<u8>, server::Handle)>>,
        connection_aborts: Mutex<Vec<tokio::sync::oneshot::Sender<()>>>,
        state_changed: tokio::sync::Notify,
    }

    impl StrictServerState {
        fn new(max_sessions: usize) -> Arc<Self> {
            Arc::new(Self {
                max_sessions,
                pause_session_open: AtomicBool::new(false),
                pause_direct_tcpip_open: AtomicBool::new(false),
                reject_direct_tcpip: AtomicBool::new(false),
                linger_zero: AtomicBool::new(false),
                active_sessions: Mutex::new(HashSet::new()),
                active_direct_tcpip: Mutex::new(HashSet::new()),
                peak_active_sessions: std::sync::atomic::AtomicUsize::new(0),
                rejected_opens: std::sync::atomic::AtomicUsize::new(0),
                exec_started: std::sync::atomic::AtomicUsize::new(0),
                disconnected_sessions: std::sync::atomic::AtomicUsize::new(0),
                flood_packets_sent: std::sync::atomic::AtomicUsize::new(0),
                pending_session_replies: Mutex::new(Vec::new()),
                pending_direct_tcpip_replies: Mutex::new(Vec::new()),
                open_exec_handles: Mutex::new(Vec::new()),
                pending_barrier_execs: Mutex::new(Vec::new()),
                connection_aborts: Mutex::new(Vec::new()),
                state_changed: tokio::sync::Notify::new(),
            })
        }

        fn abort_connections(&self) {
            let aborts = std::mem::take(&mut *self.connection_aborts.lock().unwrap());
            for tx in aborts {
                let _ = tx.send(());
            }
        }

        fn release_session(&self, channel: ChannelId) {
            self.active_sessions.lock().unwrap().remove(&channel);
            self.open_exec_handles
                .lock()
                .unwrap()
                .retain(|(id, _)| *id != channel);
            self.state_changed.notify_waiters();
        }

        fn release_direct_tcpip(&self, channel: ChannelId) {
            self.active_direct_tcpip.lock().unwrap().remove(&channel);
            self.state_changed.notify_waiters();
        }

        fn active_session_count(&self) -> usize {
            self.active_sessions.lock().unwrap().len()
        }

        fn active_direct_tcpip_count(&self) -> usize {
            self.active_direct_tcpip.lock().unwrap().len()
        }

        fn peak_sessions(&self) -> usize {
            self.peak_active_sessions.load(Ordering::SeqCst)
        }

        fn rejected_count(&self) -> usize {
            self.rejected_opens.load(Ordering::SeqCst)
        }

        async fn wait_until(&self, mut pred: impl FnMut(&Self) -> bool) {
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    let notified = self.state_changed.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    if pred(self) {
                        return;
                    }
                    notified.await;
                }
            })
            .await
            .expect("timed out waiting for expected SSH server state");
        }

        async fn release_pending_session_opens(&self) -> usize {
            let replies = std::mem::take(&mut *self.pending_session_replies.lock().unwrap());
            let count = replies.len();
            for reply in replies {
                reply.accept().await;
            }
            self.state_changed.notify_waiters();
            count
        }

        async fn release_pending_direct_tcpip_opens(&self) -> usize {
            let replies = std::mem::take(&mut *self.pending_direct_tcpip_replies.lock().unwrap());
            let count = replies.len();
            for reply in replies {
                reply.accept().await;
            }
            self.state_changed.notify_waiters();
            count
        }

        async fn finish_barrier_execs(&self) -> usize {
            let pending = std::mem::take(&mut *self.pending_barrier_execs.lock().unwrap());
            let count = pending.len();
            for (channel, payload, handle) in pending {
                let _ = handle.data(channel, payload).await;
                let _ = handle.exit_status_request(channel, 0).await;
                let _ = handle.eof(channel).await;
                self.release_session(channel);
                let _ = handle.close(channel).await;
            }
            count
        }

        async fn server_close_open_execs(&self) -> usize {
            let handles = std::mem::take(&mut *self.open_exec_handles.lock().unwrap());
            let count = handles.len();
            for (channel, handle) in handles {
                let _ = handle.eof(channel).await;
                self.release_session(channel);
                let _ = handle.close(channel).await;
            }
            count
        }
    }

    #[derive(Clone)]
    struct StrictMaxSessionsHandler {
        state: Arc<StrictServerState>,
        echo_channels: HashSet<ChannelId>,
        eof_buffered: HashMap<ChannelId, Vec<u8>>,
    }

    impl server::Handler for StrictMaxSessionsHandler {
        type Error = russh::Error;

        async fn auth_none(&mut self, _user: &str) -> Result<Auth, Self::Error> {
            Ok(Auth::Accept)
        }

        async fn channel_open_session(
            &mut self,
            channel: Channel<Msg>,
            reply: server::ChannelOpenHandle,
            _session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let id = channel.id();
            let accepted = {
                let mut active = self.state.active_sessions.lock().unwrap();
                if active.len() >= self.state.max_sessions {
                    self.state.rejected_opens.fetch_add(1, Ordering::SeqCst);
                    false
                } else {
                    active.insert(id);
                    let len = active.len();
                    self.state
                        .peak_active_sessions
                        .fetch_max(len, Ordering::SeqCst);
                    true
                }
            };
            self.state.state_changed.notify_waiters();

            if !accepted {
                reply
                    .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                    .await;
                return Ok(());
            }

            if self.state.pause_session_open.load(Ordering::SeqCst) {
                self.state
                    .pending_session_replies
                    .lock()
                    .unwrap()
                    .push(reply);
                self.state.state_changed.notify_waiters();
            } else {
                reply.accept().await;
            }
            Ok(())
        }

        async fn channel_open_direct_tcpip(
            &mut self,
            channel: Channel<Msg>,
            _host_to_connect: &str,
            _port_to_connect: u32,
            _originator_address: &str,
            _originator_port: u32,
            reply: server::ChannelOpenHandle,
            _session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            if self.state.reject_direct_tcpip.load(Ordering::SeqCst) {
                reply
                    .reject(russh::ChannelOpenFailure::AdministrativelyProhibited)
                    .await;
                return Ok(());
            }
            let id = channel.id();
            self.state.active_direct_tcpip.lock().unwrap().insert(id);
            self.echo_channels.insert(id);
            self.state.state_changed.notify_waiters();

            if self.state.pause_direct_tcpip_open.load(Ordering::SeqCst) {
                self.state
                    .pending_direct_tcpip_replies
                    .lock()
                    .unwrap()
                    .push(reply);
                self.state.state_changed.notify_waiters();
            } else {
                reply.accept().await;
            }
            Ok(())
        }

        async fn exec_request(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            let cmd = String::from_utf8_lossy(data).into_owned();
            if cmd == "reject" {
                // Match OpenSSH: send CHANNEL_FAILURE without closing the session channel.
                session.channel_failure(channel)?;
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }
            session.channel_success(channel)?;
            if cmd == "hang" {
                self.state
                    .open_exec_handles
                    .lock()
                    .unwrap()
                    .push((channel, session.handle()));
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }
            if cmd == "echo-stream" || cmd.starts_with("if command -v python3") {
                self.echo_channels.insert(channel);
                self.state
                    .open_exec_handles
                    .lock()
                    .unwrap()
                    .push((channel, session.handle()));
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }
            if cmd == "eof-then-reply" {
                self.eof_buffered.insert(channel, Vec::new());
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }
            if cmd == "interleaved" {
                session.extended_data(channel, 1, b"stderr-1".to_vec())?;
                session.data(channel, Vec::new())?;
                session.data(channel, b"hello ".to_vec())?;
                session.extended_data(channel, 1, b"stderr-2".to_vec())?;
                session.data(channel, Vec::new())?;
                session.data(channel, b"world!".to_vec())?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
                self.state.release_session(channel);
                session.close(channel)?;
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }
            if cmd == "flood-data" {
                let handle = session.handle();
                let state = Arc::clone(&self.state);
                self.state
                    .open_exec_handles
                    .lock()
                    .unwrap()
                    .push((channel, handle.clone()));
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                tokio::spawn(async move {
                    // Blast 120 distinct 8 KiB CHANNEL_DATA packets (960 KiB total,
                    // well below russh's 2 MiB SSH window, yet > russh's 100-item
                    // ChannelRef MPSC buffer) so an unread client ByteStream wedges
                    // russh's Session::run in `chan.send().await`.
                    let chunk = vec![b'x'; 8 * 1024];
                    for _ in 0..120 {
                        if handle.data(channel, chunk.clone()).await.is_err() {
                            break;
                        }
                        state.flood_packets_sent.fetch_add(1, Ordering::SeqCst);
                        state.state_changed.notify_waiters();
                    }
                });
                return Ok(());
            }
            if cmd.starts_with("barrier:") {
                self.state.pending_barrier_execs.lock().unwrap().push((
                    channel,
                    data.to_vec(),
                    session.handle(),
                ));
                self.state.exec_started.fetch_add(1, Ordering::SeqCst);
                self.state.state_changed.notify_waiters();
                return Ok(());
            }

            // Short-lived exec: complete synchronously inside the server loop
            // and free the server slot before reading any subsequent CHANNEL_OPEN.
            session.data(channel, data.to_vec())?;
            session.exit_status_request(channel, 0)?;
            session.eof(channel)?;
            self.state.release_session(channel);
            session.close(channel)?;
            self.state.exec_started.fetch_add(1, Ordering::SeqCst);
            self.state.state_changed.notify_waiters();
            Ok(())
        }

        async fn data(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            if let Some(buf) = self.eof_buffered.get_mut(&channel) {
                buf.extend_from_slice(data);
            } else if self.echo_channels.contains(&channel) {
                session.data(channel, data.to_vec())?;
            }
            Ok(())
        }

        async fn channel_eof(
            &mut self,
            channel: ChannelId,
            session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            if let Some(buf) = self.eof_buffered.remove(&channel) {
                let mut reply = b"reply:".to_vec();
                reply.extend_from_slice(&buf);
                session.data(channel, reply)?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
                self.state.release_session(channel);
                session.close(channel)?;
            }
            Ok(())
        }

        async fn channel_close(
            &mut self,
            channel: ChannelId,
            _session: &mut ServerSession,
        ) -> Result<(), Self::Error> {
            self.echo_channels.remove(&channel);
            self.eof_buffered.remove(&channel);
            self.state.release_session(channel);
            self.state.release_direct_tcpip(channel);
            Ok(())
        }
    }

    struct ResettableTcpStream {
        stream: Option<TcpStream>,
        abort_rx: tokio::sync::oneshot::Receiver<()>,
    }

    impl AsyncRead for ResettableTcpStream {
        fn poll_read(
            mut self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &mut ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            if Pin::new(&mut self.abort_rx).poll(cx).is_ready() {
                self.stream = None;
                return Poll::Ready(Err(std::io::Error::from(
                    std::io::ErrorKind::ConnectionReset,
                )));
            }
            let Some(stream) = self.stream.as_mut() else {
                return Poll::Ready(Err(std::io::Error::from(
                    std::io::ErrorKind::ConnectionReset,
                )));
            };
            Pin::new(stream).poll_read(cx, buf)
        }
    }

    impl AsyncWrite for ResettableTcpStream {
        fn poll_write(
            mut self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<std::io::Result<usize>> {
            let Some(stream) = self.stream.as_mut() else {
                return Poll::Ready(Err(std::io::Error::from(
                    std::io::ErrorKind::ConnectionReset,
                )));
            };
            Pin::new(stream).poll_write(cx, buf)
        }

        fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
            let Some(stream) = self.stream.as_mut() else {
                return Poll::Ready(Err(std::io::Error::from(
                    std::io::ErrorKind::ConnectionReset,
                )));
            };
            Pin::new(stream).poll_flush(cx)
        }

        fn poll_shutdown(
            mut self: Pin<&mut Self>,
            cx: &mut Context<'_>,
        ) -> Poll<std::io::Result<()>> {
            let Some(stream) = self.stream.as_mut() else {
                return Poll::Ready(Err(std::io::Error::from(
                    std::io::ErrorKind::ConnectionReset,
                )));
            };
            Pin::new(stream).poll_shutdown(cx)
        }
    }

    async fn spawn_strict_host(max_sessions: usize) -> (Target, Arc<StrictServerState>) {
        spawn_strict_host_with_window(max_sessions, None, None).await
    }

    async fn spawn_strict_host_with_window(
        max_sessions: usize,
        window_size: Option<u32>,
        maximum_packet_size: Option<u32>,
    ) -> (Target, Arc<StrictServerState>) {
        let state = StrictServerState::new(max_sessions);
        let host_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
        let mut config = server::Config {
            keys: vec![host_key],
            auth_rejection_time: Duration::ZERO,
            auth_rejection_time_initial: Some(Duration::ZERO),
            ..Default::default()
        };
        if let Some(win) = window_size {
            config.window_size = win;
        }
        if let Some(pkt) = maximum_packet_size {
            config.maximum_packet_size = pkt;
        }
        let config = Arc::new(config);
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let accept_state = Arc::clone(&state);
        tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                if accept_state.linger_zero.load(Ordering::SeqCst) {
                    socket.set_zero_linger().unwrap();
                }
                let (abort_tx, abort_rx) = tokio::sync::oneshot::channel();
                accept_state
                    .connection_aborts
                    .lock()
                    .unwrap()
                    .push(abort_tx);
                let stream = ResettableTcpStream {
                    stream: Some(socket),
                    abort_rx,
                };
                let handler = StrictMaxSessionsHandler {
                    state: Arc::clone(&accept_state),
                    echo_channels: HashSet::new(),
                    eof_buffered: HashMap::new(),
                };
                let cfg = Arc::clone(&config);
                let conn_state = Arc::clone(&accept_state);
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(cfg, stream, handler).await {
                        let _ = session.await;
                    }
                    conn_state
                        .disconnected_sessions
                        .fetch_add(1, Ordering::SeqCst);
                    conn_state.state_changed.notify_waiters();
                });
            }
        });
        (
            Target {
                host: "127.0.0.1".into(),
                port,
                username: "kite".into(),
            },
            state,
        )
    }

    async fn wait_for_full_permits(session: &Session) {
        tokio::time::timeout(Duration::from_secs(5), async {
            while session.session_slots.available_permits() != MAX_SESSION_CHANNELS
                || session.stream_slots.available_permits() != MAX_COMMAND_STREAMS
                || session.persistent_stream_slots.available_permits()
                    != MAX_PERSISTENT_STREAM_CHANNELS
            {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("timed out waiting for all session/stream/persistent permits to be released");
    }

    #[tokio::test]
    async fn cancelled_channel_open_session_closes_channel_and_frees_server_slot() {
        // Strict cap well below the number of cancelled opens we will run.
        let (target, server) = spawn_strict_host(4).await;
        server.pause_session_open.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        // Alternate cancelling `exec` and `open_command` while CHANNEL_OPEN is
        // in flight awaiting server confirmation (3x MaxSessions iterations).
        for i in 0..12 {
            let s = Arc::clone(&session);
            let task = tokio::spawn(async move {
                if i % 2 == 0 {
                    let _ = s.exec("echo delayed", b"").await;
                } else {
                    let _ = s.open_command("echo delayed").await;
                }
            });

            // Wait until server has received SSH_MSG_CHANNEL_OPEN and allocated a slot.
            server
                .wait_until(|st| st.pending_session_replies.lock().unwrap().len() == 1)
                .await;
            assert_eq!(server.active_session_count(), 1);

            // Abort caller BEFORE server sends CHANNEL_OPEN_CONFIRMATION.
            task.abort();
            let _ = task.await;

            // Now let the server confirm the abandoned open; client's uncancellable
            // open task must immediately send SSH_MSG_CHANNEL_CLOSE and free the slot.
            assert_eq!(server.release_pending_session_opens().await, 1);
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        }

        server.pause_session_open.store(false, Ordering::SeqCst);
        let out = session.exec("echo after-cancels", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo after-cancels");
        assert_eq!(out.exit_status, Some(0));
        assert_eq!(server.active_session_count(), 0);
        assert_eq!(server.rejected_count(), 0);
        wait_for_full_permits(&session).await;
    }

    #[tokio::test]
    async fn cancelled_channel_open_direct_tcpip_closes_channel_without_leaking() {
        let (target, server) = spawn_strict_host(4).await;
        server.pause_direct_tcpip_open.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        for _ in 0..6 {
            let s = Arc::clone(&session);
            let task = tokio::spawn(async move {
                let _ = s.open_tunnel("127.0.0.1", 8080).await;
            });

            server
                .wait_until(|st| st.pending_direct_tcpip_replies.lock().unwrap().len() == 1)
                .await;
            assert_eq!(server.active_direct_tcpip_count(), 1);

            task.abort();
            let _ = task.await;

            assert_eq!(server.release_pending_direct_tcpip_opens().await, 1);
            server
                .wait_until(|st| st.active_direct_tcpip_count() == 0)
                .await;
        }
        assert_eq!(server.active_direct_tcpip_count(), 0);
    }

    #[tokio::test]
    async fn cancelled_or_timed_out_after_open_closes_channel_and_frees_slot() {
        let (target, server) = spawn_strict_host(4).await;
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        // 1. Timeout mid-exec_inner closes channel and frees server slot.
        //    Verify deterministically that `exec_request("hang")` reached the
        //    server BEFORE the timeout expires (proving post-open timeout).
        let baseline = server.exec_started.load(Ordering::SeqCst);
        let s = Arc::clone(&session);
        let timed_out_exec = tokio::spawn(async move {
            s.exec_with_timeout("hang", b"", Duration::from_millis(200))
                .await
        });
        server
            .wait_until(|st| st.exec_started.load(Ordering::SeqCst) > baseline)
            .await;
        assert_eq!(server.active_session_count(), 1);
        let err = timed_out_exec.await.unwrap().unwrap_err();
        assert!(matches!(err, SshError::Timeout("executing command")));
        server.wait_until(|st| st.active_session_count() == 0).await;
        wait_for_full_permits(&session).await;

        // 2. Repeated hard-aborts mid-exec_inner well beyond MaxSessions = 4.
        let abort_baseline = server.exec_started.load(Ordering::SeqCst);
        for step in 1..=10 {
            let s = Arc::clone(&session);
            let task = tokio::spawn(async move {
                let _ = s.exec("hang", b"").await;
            });
            server
                .wait_until(|st| st.exec_started.load(Ordering::SeqCst) >= abort_baseline + step)
                .await;
            assert_eq!(server.active_session_count(), 1);

            task.abort();
            let _ = task.await;

            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        }

        // 3. Repeated open_command drops always send SSH_MSG_CHANNEL_CLOSE and free slots.
        for _ in 0..10 {
            let stream = session.open_command("hang").await.unwrap();
            server
                .wait_until(|st| st.open_exec_handles.lock().unwrap().len() == 1)
                .await;
            drop(stream);
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        }

        let out = session.exec("echo healthy", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo healthy");
        assert_eq!(server.rejected_count(), 0);
        assert_eq!(server.active_session_count(), 0);
    }

    #[tokio::test]
    async fn exec_rejected_channel_failure_closes_channel_and_frees_slot() {
        use tokio::io::AsyncReadExt;

        let (target, server) = spawn_strict_host(4).await;
        let session = Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
            .await
            .unwrap();

        // 1. exec() receives ChannelMsg::Failure without server-side close;
        //    client must send SSH_MSG_CHANNEL_CLOSE every time.
        for _ in 0..12 {
            let err = session.exec("reject", b"").await.unwrap_err();
            assert!(matches!(err, SshError::ExecRejected));
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        }

        // 2. open_command() receiving ChannelMsg::Failure must return an I/O error
        //    on read (never hang) and proactively close the channel + release permits.
        let mut rejected_stream = session.open_command("reject").await.unwrap();
        let mut buf = [0u8; 16];
        let read_err = rejected_stream
            .read(&mut buf)
            .await
            .expect_err("ChannelMsg::Failure on ByteStream must surface an error");
        assert!(read_err.to_string().contains("refused"));
        server.wait_until(|st| st.active_session_count() == 0).await;
        wait_for_full_permits(&session).await;
        drop(rejected_stream);

        let out = session.exec("echo still-works", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo still-works");
        assert_eq!(server.rejected_count(), 0);
    }

    #[tokio::test]
    async fn burst_exceeding_max_sessions_queues_without_administratively_prohibited() {
        // Test against exact client session cap (8) as well as OpenSSH default (10).
        for server_limit in [MAX_SESSION_CHANNELS, 10] {
            let (target, server) = spawn_strict_host(server_limit).await;
            let session = Arc::new(
                Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                    .await
                    .unwrap(),
            );

            // Launch 24 overlapping barrier execs (3x client cap, >2x OpenSSH MaxSessions 10).
            let total = 24usize;
            let mut tasks = Vec::with_capacity(total);
            for i in 0..total {
                let s = Arc::clone(&session);
                tasks.push(tokio::spawn(async move {
                    let cmd = format!("barrier:{i}");
                    let out = s.exec(&cmd, b"").await.expect("queued exec must succeed");
                    assert_eq!(out.stdout, cmd.as_bytes());
                    assert_eq!(out.exit_status, Some(0));
                }));
            }

            // Release batches deterministically until all 24 have executed.
            let mut completed = 0usize;
            while completed < total {
                let expected_batch = (total - completed).min(MAX_SESSION_CHANNELS);
                server
                    .wait_until(|st| {
                        st.pending_barrier_execs.lock().unwrap().len() >= expected_batch
                    })
                    .await;
                assert!(
                    server.active_session_count() <= MAX_SESSION_CHANNELS,
                    "active sessions {} exceeded client cap {}",
                    server.active_session_count(),
                    MAX_SESSION_CHANNELS
                );
                completed += server.finish_barrier_execs().await;
            }

            for task in tasks {
                task.await.unwrap();
            }

            assert_eq!(server.rejected_count(), 0);
            assert!(server.peak_sessions() <= MAX_SESSION_CHANNELS);
            assert_eq!(server.peak_sessions(), MAX_SESSION_CHANNELS);
            assert_eq!(server.active_session_count(), 0);
            wait_for_full_permits(&session).await;
        }
    }

    #[tokio::test]
    async fn subscription_has_one_slot_without_taking_a_chat_or_command_permit() {
        let (target, server) = spawn_strict_host(10).await;
        let session = Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
            .await
            .unwrap();
        let stream = session.open_subscription("echo-stream").await.unwrap();
        assert_eq!(session.channels.subscription_slot.available_permits(), 0);
        assert_eq!(
            session.available_persistent_stream_permits(),
            MAX_PERSISTENT_STREAM_CHANNELS
        );
        assert_eq!(
            session.stream_slots.available_permits(),
            MAX_COMMAND_STREAMS
        );
        assert_eq!(
            session.session_slots.available_permits(),
            MAX_SESSION_CHANNELS
        );
        assert!(
            tokio::time::timeout(
                Duration::from_millis(50),
                session.open_subscription("echo-stream")
            )
            .await
            .is_err()
        );
        drop(stream);
        let again = tokio::time::timeout(
            Duration::from_secs(4),
            session.open_subscription("echo-stream"),
        )
        .await
        .unwrap()
        .unwrap();
        drop(again);
        session.close().await.unwrap();
        assert_eq!(server.rejected_count(), 0);
    }

    #[tokio::test]
    async fn persistent_streams_do_not_starve_exec_and_release_on_drop_and_remote_close() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let (target, server) = spawn_strict_host(10).await;
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        // Saturate all MAX_COMMAND_STREAMS (= 6) persistent open_command slots.
        let mut streams = Vec::new();
        for _ in 0..MAX_COMMAND_STREAMS {
            streams.push(session.open_command("echo-stream").await.unwrap());
        }
        server
            .wait_until(|st| st.active_session_count() == MAX_COMMAND_STREAMS)
            .await;
        assert_eq!(session.stream_slots.available_permits(), 0);
        assert_eq!(
            session.session_slots.available_permits(),
            MAX_SESSION_CHANNELS - MAX_COMMAND_STREAMS
        );

        // Verify ByteStream read/write still functions properly on a live stream.
        streams[0].write_all(b"ping").await.unwrap();
        let mut reply = [0u8; 4];
        streams[0].read_exact(&mut reply).await.unwrap();
        assert_eq!(&reply, b"ping");

        // Run a burst of concurrent short execs while all stream_slots are held:
        // they must succeed using the reserved exec slots without starving or deadlocking.
        let mut exec_tasks = Vec::new();
        for i in 0..10 {
            let s = Arc::clone(&session);
            exec_tasks.push(tokio::spawn(async move {
                let cmd = format!("echo short-{i}");
                let out = s.exec(&cmd, b"").await.unwrap();
                assert_eq!(out.stdout, cmd.as_bytes());
                assert_eq!(out.exit_status, Some(0));
            }));
        }
        for task in exec_tasks {
            task.await.unwrap();
        }
        assert_eq!(server.rejected_count(), 0);

        // A 7th open_command must queue behind stream_slots until one stream drops.
        let s = Arc::clone(&session);
        let queued_stream = tokio::spawn(async move { s.open_command("echo-stream").await });
        session.channels.wait_for_pending_waiters(1).await;
        assert!(
            !queued_stream.is_finished(),
            "7th open_command must stay parked while all stream_slots are held"
        );
        // Drop one persistent stream -> closes its server channel and unblocks the 7th.
        drop(streams.pop().unwrap());
        let seventh = tokio::time::timeout(Duration::from_secs(5), queued_stream)
            .await
            .expect("queued open_command must unblock once a stream drops")
            .unwrap()
            .unwrap();
        streams.push(seventh);
        server
            .wait_until(|st| {
                st.active_session_count() == MAX_COMMAND_STREAMS
                    && st.open_exec_handles.lock().unwrap().len() == MAX_COMMAND_STREAMS
            })
            .await;

        // Simulate retained WriteHalf<ByteStream> after server closes remote channels:
        // split all 6 streams and keep their WriteHalf alive while server closes them.
        let retained_writers: Vec<_> = streams
            .into_iter()
            .map(|stream| {
                let (_r, w) = tokio::io::split(stream);
                w
            })
            .collect();
        assert_eq!(server.server_close_open_execs().await, MAX_COMMAND_STREAMS);
        // HostKeyHandler::channel_close must release permits immediately even
        // though retained_writers has not been dropped yet.
        wait_for_full_permits(&session).await;

        // Opening a fresh stream and running exec succeeds while old WriteHalfs exist.
        let fresh = session.open_command("echo-stream").await.unwrap();
        let out = session.exec("echo post-remote-close", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo post-remote-close");

        // Dropping retained_writers afterwards must be a safe no-op (no double release).
        drop(retained_writers);
        drop(fresh);
        server.wait_until(|st| st.active_session_count() == 0).await;
        wait_for_full_permits(&session).await;
        assert_eq!(server.rejected_count(), 0);
    }

    #[tokio::test]
    async fn open_tunnel_fallback_tracks_permits_and_disconnect_wakes_waiters() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let (target, server) = spawn_strict_host(10).await;
        server.reject_direct_tcpip.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        // Tailscale-style fallback opens a session channel and holds both permits.
        let mut tunnel = session.open_tunnel("127.0.0.1", 49940).await.unwrap();
        server.wait_until(|st| st.active_session_count() == 1).await;
        assert_eq!(
            session.session_slots.available_permits(),
            MAX_SESSION_CHANNELS - 1
        );
        assert_eq!(
            session.stream_slots.available_permits(),
            MAX_COMMAND_STREAMS - 1
        );

        tunnel.write_all(b"hi").await.unwrap();
        let mut buf = [0u8; 2];
        tunnel.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"hi");

        drop(tunnel);
        server.wait_until(|st| st.active_session_count() == 0).await;
        wait_for_full_permits(&session).await;

        // Saturate stream_slots, park a waiter, then close the SSH session:
        // the waiter must wake immediately with Disconnect instead of waiting 15s.
        let mut streams = Vec::new();
        for _ in 0..MAX_COMMAND_STREAMS {
            streams.push(session.open_command("hang").await.unwrap());
        }
        let s = Arc::clone(&session);
        let waiter = tokio::spawn(async move { s.open_command("hang").await });
        session.channels.wait_for_pending_waiters(1).await;
        assert!(
            !waiter.is_finished(),
            "waiter must be parked on stream_slots before disconnect"
        );
        session.close().await.unwrap();

        let err = tokio::time::timeout(Duration::from_secs(2), waiter)
            .await
            .expect("disconnect must wake blocked semaphore waiters immediately")
            .unwrap()
            .err()
            .expect("open_command on closed session must fail");
        assert!(matches!(err, SshError::Protocol(_)));
        drop(streams);
    }

    #[tokio::test]
    async fn abrupt_tcp_reset_wakes_blocked_permit_waiters() {
        let (target, server) = spawn_strict_host(10).await;
        server.linger_zero.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        // Saturate both stream_slots (6) and the remaining session_slots (2).
        let mut streams = Vec::new();
        for _ in 0..MAX_COMMAND_STREAMS {
            streams.push(session.open_command("hang").await.unwrap());
        }
        let mut hanging_execs = Vec::new();
        for _ in 0..(MAX_SESSION_CHANNELS - MAX_COMMAND_STREAMS) {
            let s = Arc::clone(&session);
            hanging_execs.push(tokio::spawn(async move { s.exec("hang", b"").await }));
        }
        server
            .wait_until(|st| st.open_exec_handles.lock().unwrap().len() == MAX_SESSION_CHANNELS)
            .await;
        assert_eq!(session.stream_slots.available_permits(), 0);
        assert_eq!(session.session_slots.available_permits(), 0);

        // Park one waiter on stream_slots and one waiter on session_slots.
        let s1 = Arc::clone(&session);
        let stream_waiter = tokio::spawn(async move { s1.open_command("hang").await });
        let s2 = Arc::clone(&session);
        let exec_waiter = tokio::spawn(async move { s2.exec("echo blocked", b"").await });

        session.channels.wait_for_pending_waiters(2).await;
        assert!(
            !stream_waiter.is_finished(),
            "open_command waiter must be parked on stream_slots before TCP reset"
        );
        assert!(
            !exec_waiter.is_finished(),
            "exec waiter must be parked on session_slots before TCP reset"
        );

        // Drop the server TCP socket with SO_LINGER(0) to emit a TCP RST,
        // exercising russh's `stream_write.shutdown().await?` early-return path
        // that drops HostKeyHandler without invoking Handler::disconnected.
        server.abort_connections();

        let stream_err = tokio::time::timeout(Duration::from_secs(2), stream_waiter)
            .await
            .expect("abrupt TCP reset must wake stream_slots waiter promptly")
            .unwrap()
            .err()
            .expect("open_command after TCP reset must fail");
        assert!(matches!(stream_err, SshError::Protocol(_)));

        let exec_err = tokio::time::timeout(Duration::from_secs(2), exec_waiter)
            .await
            .expect("abrupt TCP reset must wake session_slots waiter promptly")
            .unwrap()
            .expect_err("exec after TCP reset must fail");
        assert!(matches!(exec_err, SshError::Protocol(_)));

        for task in hanging_execs {
            let _ = tokio::time::timeout(Duration::from_secs(2), task).await;
        }
        drop(streams);
    }

    #[tokio::test]
    async fn shutdown_enotconn_bypassing_disconnected_callback_still_wakes_waiters() {
        // Wraps a real TCP stream so `poll_shutdown` returns `NotConnected`,
        // reproducing BSD/macOS `shutdown(SHUT_WR) -> ENOTCONN` where `russh`
        // returns early at `stream_write.shutdown().await?` and drops
        // `HostKeyHandler` without ever invoking `Handler::disconnected`.
        struct ShutdownNotConnectedStream(TcpStream);

        impl AsyncRead for ShutdownNotConnectedStream {
            fn poll_read(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
                buf: &mut ReadBuf<'_>,
            ) -> Poll<std::io::Result<()>> {
                Pin::new(&mut self.0).poll_read(cx, buf)
            }
        }

        impl AsyncWrite for ShutdownNotConnectedStream {
            fn poll_write(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
                buf: &[u8],
            ) -> Poll<std::io::Result<usize>> {
                Pin::new(&mut self.0).poll_write(cx, buf)
            }

            fn poll_flush(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
            ) -> Poll<std::io::Result<()>> {
                Pin::new(&mut self.0).poll_flush(cx)
            }

            fn poll_shutdown(
                self: Pin<&mut Self>,
                _cx: &mut Context<'_>,
            ) -> Poll<std::io::Result<()>> {
                Poll::Ready(Err(std::io::Error::from(std::io::ErrorKind::NotConnected)))
            }
        }

        let (target, server) = spawn_strict_host(10).await;
        server.linger_zero.store(true, Ordering::SeqCst);

        let (socket, _) = connect_tcp(&target, true).await.unwrap();
        let presented = Arc::new(Mutex::new(None));
        let channels = Arc::new(ChannelRegistry::new(
            MAX_SESSION_CHANNELS,
            MAX_COMMAND_STREAMS,
        ));
        let handler = HostKeyHandler {
            trusted: None,
            presented: Arc::clone(&presented),
            allow_unpinned_host_key: Arc::new(AtomicBool::new(true)),
            channels: Arc::clone(&channels),
        };
        let kill_switch = Arc::new(TransportKillSwitch::default());
        let mut handle = client::connect_stream(
            client_config(),
            AbortableStream::new(ShutdownNotConnectedStream(socket), Arc::clone(&kill_switch)),
            handler,
        )
        .await
        .unwrap();
        let host_key = presented.lock().unwrap().take().unwrap();
        assert!(
            handle
                .authenticate_none(target.username.clone())
                .await
                .unwrap()
                .success()
        );
        let session = Arc::new(Session::new(handle, host_key, channels, kill_switch));

        let mut streams = Vec::new();
        for _ in 0..MAX_COMMAND_STREAMS {
            streams.push(session.open_command("hang").await.unwrap());
        }
        let mut hanging_execs = Vec::new();
        for _ in 0..(MAX_SESSION_CHANNELS - MAX_COMMAND_STREAMS) {
            let s = Arc::clone(&session);
            hanging_execs.push(tokio::spawn(async move { s.exec("hang", b"").await }));
        }
        server
            .wait_until(|st| st.open_exec_handles.lock().unwrap().len() == MAX_SESSION_CHANNELS)
            .await;

        let s1 = Arc::clone(&session);
        let stream_waiter = tokio::spawn(async move { s1.open_command("hang").await });
        let s2 = Arc::clone(&session);
        let exec_waiter = tokio::spawn(async move { s2.exec("echo blocked", b"").await });

        session.channels.wait_for_pending_waiters(2).await;
        assert!(!stream_waiter.is_finished());
        assert!(!exec_waiter.is_finished());

        // Trigger server-side disconnect; client's `ShutdownNotConnectedStream`
        // guarantees `stream_write.shutdown().await?` returns `NotConnected`
        // before `Handler::disconnected`, relying strictly on `HostKeyHandler::drop`.
        server.abort_connections();

        let stream_err = tokio::time::timeout(Duration::from_secs(2), stream_waiter)
            .await
            .expect(
                "HostKeyHandler::drop must wake stream_slots waiter when shutdown returns ENOTCONN",
            )
            .unwrap()
            .err()
            .expect("open_command after disconnect must fail");
        assert!(matches!(stream_err, SshError::Protocol(_)));

        let exec_err = tokio::time::timeout(Duration::from_secs(2), exec_waiter)
            .await
            .expect(
                "HostKeyHandler::drop must wake session_slots waiter when shutdown returns ENOTCONN",
            )
            .unwrap()
            .expect_err("exec after disconnect must fail");
        assert!(matches!(exec_err, SshError::Protocol(_)));

        for task in hanging_execs {
            let _ = tokio::time::timeout(Duration::from_secs(2), task).await;
        }
        drop(streams);
    }

    #[tokio::test]
    async fn unresponsive_channel_open_session_triggers_hard_timeout_and_disconnects() {
        let (target, server) = spawn_strict_host(10).await;
        let (timeout_gate_tx, timeout_gate_rx) = tokio::sync::watch::channel(false);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap()
                .with_channel_open_hard_timeout(Duration::ZERO)
                .with_channel_open_timeout_gate(timeout_gate_rx),
        );

        // Hold MAX_SESSION_CHANNELS - 1 slots open so one stuck open saturates all permits.
        let mut streams = Vec::new();
        for _ in 0..MAX_COMMAND_STREAMS {
            streams.push(session.open_command("hang").await.unwrap());
        }
        let mut hanging_execs = Vec::new();
        for _ in 0..(MAX_SESSION_CHANNELS - MAX_COMMAND_STREAMS - 1) {
            let s = Arc::clone(&session);
            hanging_execs.push(tokio::spawn(async move { s.exec("hang", b"").await }));
        }
        server
            .wait_until(|st| st.open_exec_handles.lock().unwrap().len() == MAX_SESSION_CHANNELS - 1)
            .await;

        // Now keep TCP/SSH alive while never confirming `channel_open_session`.
        server.pause_session_open.store(true, Ordering::SeqCst);
        let s_stuck = Arc::clone(&session);
        let stuck_caller = tokio::spawn(async move { s_stuck.exec("echo never", b"").await });
        server
            .wait_until(|st| st.pending_session_replies.lock().unwrap().len() == 1)
            .await;

        // Abort caller so only the background open task remains holding the last permit.
        stuck_caller.abort();
        let _ = stuck_caller.await;
        assert_eq!(session.session_slots.available_permits(), 0);
        assert_eq!(session.channels.in_flight_opens(), 1);
        assert!(!session.is_closed());

        // Park another caller on session_slots.
        let s_waiter = Arc::clone(&session);
        let waiter = tokio::spawn(async move { s_waiter.exec("echo blocked", b"").await });
        session.channels.wait_for_pending_waiters(1).await;
        assert!(!waiter.is_finished());

        // Release the gated hard deadline now that setup is 100% established:
        // the background hard deadline must poison/disconnect the stuck transport
        // and wake waiters promptly.
        timeout_gate_tx.send_replace(true);

        let waiter_err = tokio::time::timeout(Duration::from_secs(2), waiter)
            .await
            .expect("hard channel-open timeout must disconnect transport and wake waiters")
            .unwrap()
            .expect_err("waiter must fail with Disconnect after hard open timeout");
        assert!(matches!(waiter_err, SshError::Protocol(_)));
        assert!(
            session.is_closed(),
            "session must report is_closed() after hard channel-open timeout"
        );
        session.channels.wait_for_in_flight_opens(0).await;
        server
            .wait_until(|st| st.disconnected_sessions.load(Ordering::SeqCst) >= 1)
            .await;

        let post_err = session.exec("echo after", b"").await.unwrap_err();
        assert!(matches!(post_err, SshError::Protocol(_)));

        for task in hanging_execs {
            let _ = tokio::time::timeout(Duration::from_secs(2), task).await;
        }
        drop(streams);
    }

    #[tokio::test]
    async fn unresponsive_direct_tcpip_is_bounded_and_hard_timeout_disconnects() {
        let (target, server) = spawn_strict_host(10).await;
        server.pause_direct_tcpip_open.store(true, Ordering::SeqCst);
        let (timeout_gate_tx, timeout_gate_rx) = tokio::sync::watch::channel(false);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap()
                .with_channel_open_hard_timeout(Duration::ZERO)
                .with_channel_open_timeout_gate(timeout_gate_rx),
        );

        // Saturate MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS (= 16) concurrent opens.
        let mut callers = Vec::with_capacity(MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS);
        for _ in 0..MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS {
            let s = Arc::clone(&session);
            callers.push(tokio::spawn(async move {
                s.open_tunnel("127.0.0.1", 8080).await
            }));
        }
        server
            .wait_until(|st| {
                st.pending_direct_tcpip_replies.lock().unwrap().len()
                    == MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS
            })
            .await;
        assert_eq!(session.direct_tcpip_open_slots.available_permits(), 0);
        assert_eq!(
            session.channels.in_flight_opens(),
            MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS
        );

        // 17th open_tunnel must park on direct_tcpip_open_slots without spawning
        // an unbounded background open task.
        let s_extra = Arc::clone(&session);
        let extra_waiter =
            tokio::spawn(async move { s_extra.open_tunnel("127.0.0.1", 8080).await });
        session.channels.wait_for_pending_waiters(1).await;
        assert!(!extra_waiter.is_finished());
        assert_eq!(
            server.pending_direct_tcpip_replies.lock().unwrap().len(),
            MAX_IN_FLIGHT_DIRECT_TCPIP_OPENS
        );

        // Abort the 16 original callers; background open tasks retain their permits
        // until the gated hard deadline fires and disconnects the stuck transport.
        for caller in callers {
            caller.abort();
            let _ = caller.await;
        }
        assert_eq!(session.direct_tcpip_open_slots.available_permits(), 0);
        assert!(!session.is_closed());

        timeout_gate_tx.send_replace(true);

        let err = tokio::time::timeout(Duration::from_secs(2), extra_waiter)
            .await
            .expect("hard direct-tcpip open timeout must wake parked open_tunnel waiter")
            .unwrap()
            .err()
            .expect("extra open_tunnel waiter must fail with Disconnect");
        assert!(matches!(err, SshError::Protocol(_)));
        assert!(session.is_closed());
        session.channels.wait_for_in_flight_opens(0).await;
        server
            .wait_until(|st| st.disconnected_sessions.load(Ordering::SeqCst) >= 1)
            .await;
    }

    #[tokio::test]
    async fn persistent_stream_limit_preserves_open_command_headroom_under_cancelled_opens() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let (target, server) = spawn_strict_host(10).await;
        server.pause_session_open.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap()
                .with_persistent_stream_wait_timeout(Duration::from_millis(80)),
        );

        // Launch 4 `open_persistent_command` calls that stall awaiting confirmation,
        // then abort all 4 callers so their background open tasks keep holding all 4
        // `persistent_stream_slots` (and 4 of 6 `stream_slots`).
        let mut callers = Vec::with_capacity(MAX_PERSISTENT_STREAM_CHANNELS);
        for _ in 0..MAX_PERSISTENT_STREAM_CHANNELS {
            let s = Arc::clone(&session);
            callers.push(tokio::spawn(async move {
                s.open_persistent_command("hang").await
            }));
        }
        server
            .wait_until(|st| {
                st.pending_session_replies.lock().unwrap().len() == MAX_PERSISTENT_STREAM_CHANNELS
            })
            .await;
        for caller in callers {
            caller.abort();
            let _ = caller.await;
        }
        assert_eq!(session.available_persistent_stream_permits(), 0);
        assert_eq!(
            session.stream_slots.available_permits(),
            MAX_COMMAND_STREAMS - MAX_PERSISTENT_STREAM_CHANNELS
        );

        // 5th `open_persistent_command` must fail fast with `PersistentStreamLimit`
        // without touching `stream_slots` or opening a 5th SSH channel.
        let limit_err = tokio::time::timeout(
            Duration::from_secs(2),
            session.open_persistent_command("hang"),
        )
        .await
        .expect("5th open_persistent_command must fail fast")
        .err()
        .expect("5th open_persistent_command must reject at PersistentStreamLimit");
        assert!(
            matches!(limit_err, SshError::PersistentStreamLimit),
            "expected PersistentStreamLimit, got {limit_err:?}"
        );
        assert_eq!(
            server.pending_session_replies.lock().unwrap().len(),
            MAX_PERSISTENT_STREAM_CHANNELS
        );

        // Meanwhile, allow new short-lived `open_command` calls (`terminal-api`)
        // to proceed: 2 concurrent `open_command` streams + `exec` MUST succeed
        // simultaneously using the 2 physically reserved `stream_slots`.
        server.pause_session_open.store(false, Ordering::SeqCst);
        let (res1, res2, exec_res) = tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(
                session.open_command("echo-stream"),
                session.open_command("echo-stream"),
                session.exec("echo headroom", b""),
            )
        })
        .await
        .expect("2 concurrent open_command + exec must succeed while 4 persistent opens are stuck");
        let mut cmd1 = res1.unwrap();
        let mut cmd2 = res2.unwrap();
        let exec_out = exec_res.unwrap();
        assert_eq!(exec_out.stdout, b"echo headroom");

        // Exercise both short-lived command streams concurrently while the 4
        // abandoned persistent opens are still stuck in flight.
        cmd1.write_all(b"rpc1").await.unwrap();
        cmd2.write_all(b"rpc2").await.unwrap();
        let mut b1 = [0u8; 4];
        let mut b2 = [0u8; 4];
        cmd1.read_exact(&mut b1).await.unwrap();
        cmd2.read_exact(&mut b2).await.unwrap();
        assert_eq!(&b1, b"rpc1");
        assert_eq!(&b2, b"rpc2");
        drop(cmd1);
        drop(cmd2);

        // Release the 4 abandoned persistent confirmations -> client immediately
        // closes them and restores all permits (persistent, stream, and session).
        assert_eq!(
            server.release_pending_session_opens().await,
            MAX_PERSISTENT_STREAM_CHANNELS
        );
        server.wait_until(|st| st.active_session_count() == 0).await;
        wait_for_full_permits(&session).await;
        assert_eq!(server.rejected_count(), 0);

        // Verify disconnect wakes a waiter parked on `persistent_stream_slots`
        // with `Protocol(Disconnect)`, NOT `PersistentStreamLimit`.
        let session_long = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap()
                .with_persistent_stream_wait_timeout(Duration::from_secs(10)),
        );
        let mut persistent = Vec::new();
        for _ in 0..MAX_PERSISTENT_STREAM_CHANNELS {
            persistent.push(session_long.open_persistent_command("hang").await.unwrap());
        }
        let s_wait = Arc::clone(&session_long);
        let persistent_waiter =
            tokio::spawn(async move { s_wait.open_persistent_command("hang").await });
        session_long.channels.wait_for_pending_waiters(1).await;
        session_long.close().await.unwrap();

        let dc_err = tokio::time::timeout(Duration::from_secs(2), persistent_waiter)
            .await
            .expect("disconnect must wake persistent_stream_slots waiter promptly")
            .unwrap()
            .err()
            .expect("open_persistent_command on closed session must fail");
        assert!(
            matches!(dc_err, SshError::Protocol(_)),
            "expected Protocol(Disconnect), got {dc_err:?}"
        );
        drop(persistent);
    }

    #[tokio::test]
    async fn late_confirmation_after_disconnect_never_delivers_channel() {
        // Verify BOTH session (`exec`) and `direct-tcpip` (`open_tunnel`) opens
        // never deliver a `ManagedChannel` when the server confirms right after
        // the transport has already been marked disconnected (poisoned).
        let (target, server) = spawn_strict_host(10).await;
        server.pause_session_open.store(true, Ordering::SeqCst);
        server.pause_direct_tcpip_open.store(true, Ordering::SeqCst);
        let session = Arc::new(
            Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap(),
        );

        let s1 = Arc::clone(&session);
        let session_open = tokio::spawn(async move { s1.open_command("hang").await });
        let s2 = Arc::clone(&session);
        let tcpip_open = tokio::spawn(async move { s2.open_tunnel("127.0.0.1", 8080).await });

        server
            .wait_until(|st| {
                st.pending_session_replies.lock().unwrap().len() == 1
                    && st.pending_direct_tcpip_replies.lock().unwrap().len() == 1
            })
            .await;

        // Poison the channel registry BEFORE releasing the late server confirmations
        // (while TCP is still alive so russh actually delivers `Ok(channel)` to the
        // background tasks!).
        session.channels.on_disconnected();
        assert_eq!(server.release_pending_session_opens().await, 1);
        assert_eq!(server.release_pending_direct_tcpip_opens().await, 1);

        let err1 = tokio::time::timeout(Duration::from_secs(2), session_open)
            .await
            .expect("session open must fail promptly after poison")
            .unwrap()
            .err()
            .expect("late session confirmation on poisoned transport must never succeed");
        assert!(matches!(err1, SshError::Protocol(_)));

        let err2 = tokio::time::timeout(Duration::from_secs(2), tcpip_open)
            .await
            .expect("direct-tcpip open must fail promptly after poison")
            .unwrap()
            .err()
            .expect("late direct-tcpip confirmation on poisoned transport must never succeed");
        assert!(matches!(err2, SshError::Protocol(_)));
        session.channels.wait_for_in_flight_opens(0).await;
    }

    #[tokio::test]
    async fn hard_timeout_kill_switch_tears_down_stalled_transport_when_disconnect_blocked() {
        // Wraps a real TCP stream whose `poll_write` stalls forever once `stall_writes`
        // is enabled, simulating a backpressured/wedged transport where graceful
        // `handle.disconnect()` cannot flush and only `TransportKillSwitch::kill()`
        // can terminate the russh task and close the socket.
        struct StallWriteStream {
            inner: TcpStream,
            stall_writes: Arc<AtomicBool>,
            write_stalled_flag: Arc<AtomicBool>,
            write_stalled: Arc<tokio::sync::Notify>,
        }

        impl AsyncRead for StallWriteStream {
            fn poll_read(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
                buf: &mut ReadBuf<'_>,
            ) -> Poll<std::io::Result<()>> {
                Pin::new(&mut self.inner).poll_read(cx, buf)
            }
        }

        impl AsyncWrite for StallWriteStream {
            fn poll_write(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
                buf: &[u8],
            ) -> Poll<std::io::Result<usize>> {
                if self.stall_writes.load(Ordering::SeqCst) {
                    self.write_stalled_flag.store(true, Ordering::SeqCst);
                    self.write_stalled.notify_waiters();
                    return Poll::Pending;
                }
                Pin::new(&mut self.inner).poll_write(cx, buf)
            }

            fn poll_flush(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
            ) -> Poll<std::io::Result<()>> {
                if self.stall_writes.load(Ordering::SeqCst) {
                    self.write_stalled_flag.store(true, Ordering::SeqCst);
                    self.write_stalled.notify_waiters();
                    return Poll::Pending;
                }
                Pin::new(&mut self.inner).poll_flush(cx)
            }

            fn poll_shutdown(
                mut self: Pin<&mut Self>,
                cx: &mut Context<'_>,
            ) -> Poll<std::io::Result<()>> {
                if self.stall_writes.load(Ordering::SeqCst) {
                    self.write_stalled_flag.store(true, Ordering::SeqCst);
                    self.write_stalled.notify_waiters();
                    return Poll::Pending;
                }
                Pin::new(&mut self.inner).poll_shutdown(cx)
            }
        }

        let (target, server) = spawn_strict_host(10).await;
        server.pause_session_open.store(true, Ordering::SeqCst);

        let (socket, _) = connect_tcp(&target, true).await.unwrap();
        let stall_writes = Arc::new(AtomicBool::new(false));
        let write_stalled_flag = Arc::new(AtomicBool::new(false));
        let write_stalled = Arc::new(tokio::sync::Notify::new());
        let presented = Arc::new(Mutex::new(None));
        let channels = Arc::new(ChannelRegistry::new(
            MAX_SESSION_CHANNELS,
            MAX_COMMAND_STREAMS,
        ));
        // Deliberately omit OS `on_kill` here so this test specifically proves
        // `AbortableStream`'s write-waker `BrokenPipe` path breaks a stalled `poll_write`.
        let kill_switch = Arc::new(TransportKillSwitch::default());
        let handler = HostKeyHandler {
            trusted: None,
            presented: Arc::clone(&presented),
            allow_unpinned_host_key: Arc::new(AtomicBool::new(true)),
            channels: Arc::clone(&channels),
        };
        let mut handle = client::connect_stream(
            client_config(),
            AbortableStream::new(
                StallWriteStream {
                    inner: socket,
                    stall_writes: Arc::clone(&stall_writes),
                    write_stalled_flag: Arc::clone(&write_stalled_flag),
                    write_stalled: Arc::clone(&write_stalled),
                },
                Arc::clone(&kill_switch),
            ),
            handler,
        )
        .await
        .unwrap();
        let host_key = presented.lock().unwrap().take().unwrap();
        assert!(
            handle
                .authenticate_none(target.username.clone())
                .await
                .unwrap()
                .success()
        );
        let (timeout_gate_tx, timeout_gate_rx) = tokio::sync::watch::channel(false);
        let session = Arc::new(
            Session::new(handle, host_key, channels, Arc::clone(&kill_switch))
                .with_channel_open_hard_timeout(Duration::ZERO)
                .with_channel_open_timeout_gate(timeout_gate_rx)
                .with_hard_timeout_disconnect_grace(Duration::from_millis(50)),
        );

        let s = Arc::clone(&session);
        let stuck = tokio::spawn(async move { s.exec("echo stalled", b"").await });
        server
            .wait_until(|st| st.pending_session_replies.lock().unwrap().len() == 1)
            .await;

        // Permanently stall outbound TCP writes and trigger an outbound write so
        // russh's event loop deterministically enters `poll_write -> Pending`
        // (registering `AbortableStream`'s write waker) BEFORE tripping the gate.
        stall_writes.store(true, Ordering::SeqCst);
        let s_probe = Arc::clone(&session);
        let probe = tokio::spawn(async move { s_probe.exec("echo trigger-write", b"").await });
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let notified = write_stalled.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                if write_stalled_flag.load(Ordering::SeqCst) {
                    return;
                }
                notified.await;
            }
        })
        .await
        .expect("russh event loop must deterministically enter stalled poll_write");

        timeout_gate_tx.send_replace(true);

        let err = tokio::time::timeout(Duration::from_secs(2), stuck)
            .await
            .expect("hard timeout kill switch must fail stuck caller promptly")
            .unwrap()
            .expect_err("stuck exec must fail with Disconnect");
        assert!(matches!(err, SshError::Protocol(_)));
        let probe_err = tokio::time::timeout(Duration::from_secs(2), probe)
            .await
            .expect("probing exec must fail promptly after kill switch")
            .unwrap()
            .expect_err("probing exec must fail with Disconnect");
        assert!(matches!(probe_err, SshError::Protocol(_)));
        assert!(kill_switch.is_killed());
        assert!(session.is_closed());
        session.channels.wait_for_in_flight_opens(0).await;
        // Proves AbortableStream physically dropped the TCP socket despite stalled writes.
        server
            .wait_until(|st| st.disconnected_sessions.load(Ordering::SeqCst) >= 1)
            .await;
    }

    #[tokio::test]
    async fn hard_timeout_kill_switch_disconnects_even_when_russh_blocked_on_mpsc() {
        tokio::time::timeout(Duration::from_secs(10), async {
            let (target, server) = spawn_strict_host(10).await;
            let (timeout_gate_tx, timeout_gate_rx) = tokio::sync::watch::channel(false);
            let session = Arc::new(
                Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                    .await
                    .unwrap()
                    .with_channel_open_hard_timeout(Duration::ZERO)
                    .with_channel_open_timeout_gate(timeout_gate_rx)
                    .with_hard_timeout_disconnect_grace(Duration::from_millis(50)),
            );

            // Open a ByteStream and deliberately NEVER read from it while the
            // server blasts 120 distinct 8 KiB CHANNEL_DATA packets (plus the
            // initial CHANNEL_SUCCESS occupying slot 1 of the 100-item MPSC).
            // Waiting until the client's `AbortableStream::poll_read` has read
            // >= 100 * 8 KiB (strictly > 99 * (8 KiB + <=64B framing)) proves
            // >= 100 distinct CHANNEL_DATA packets entered russh's loop while
            // `unread_stream` drained 0 bytes, saturating the 100-item MPSC
            // and wedging `Session::run` in `chan.send().await`.
            let baseline_read = session.kill_switch.bytes_read();
            let unread_stream = session.open_command("flood-data").await.unwrap();
            server
                .wait_until(|st| st.flood_packets_sent.load(Ordering::SeqCst) >= 105)
                .await;
            session
                .kill_switch
                .wait_for_bytes_read(baseline_read + 100 * 8 * 1024)
                .await;

            // Start a second open while `unread_stream` is still held unread.
            // Because russh's event loop is wedged in `chan.send().await`, this
            // open cannot confirm and must be broken by hard timeout + OS-level
            // `TcpStream::shutdown(Shutdown::Both)`.
            let s = Arc::clone(&session);
            let stuck = tokio::spawn(async move { s.exec("echo blocked-by-mpsc", b"").await });
            session.channels.wait_for_in_flight_opens(1).await;

            timeout_gate_tx.send_replace(true);

            let err = tokio::time::timeout(Duration::from_secs(2), stuck)
                .await
                .expect("hard timeout OS socket shutdown must fail stuck open promptly")
                .unwrap()
                .expect_err("stuck exec must fail with Disconnect");
            assert!(matches!(err, SshError::Protocol(_)));
            assert!(session.kill_switch.is_killed());
            assert!(session.is_closed());
            session.channels.wait_for_in_flight_opens(0).await;

            // Server MUST observe TCP disconnect promptly WHILE `unread_stream`
            // is still held unread (proving OS-level shutdown bypassed the wedged
            // russh MPSC loop).
            tokio::time::timeout(
                Duration::from_secs(2),
                server.wait_until(|st| st.disconnected_sessions.load(Ordering::SeqCst) >= 1),
            )
            .await
            .expect("server must observe TCP disconnect while unread ByteStream is still held");

            drop(unread_stream);
        })
        .await
        .expect("hard_timeout_kill_switch_disconnects_even_when_russh_blocked_on_mpsc timed out");
    }

    #[tokio::test]
    async fn byte_stream_half_close_eof_delivers_full_response() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        tokio::time::timeout(Duration::from_secs(10), async {
            let (target, server) = spawn_strict_host(10).await;
            let session = Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap();

            let mut stream = session.open_command("eof-then-reply").await.unwrap();
            stream.write_all(b"download-request-body").await.unwrap();
            stream.flush().await.unwrap();
            // Send SSH CHANNEL_EOF so the server knows request input is complete
            // and emits the response payload.
            stream.shutdown().await.unwrap();

            let mut response = Vec::new();
            stream.read_to_end(&mut response).await.unwrap();
            assert_eq!(response, b"reply:download-request-body");

            drop(stream);
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        })
        .await
        .expect("byte_stream_half_close_eof_delivers_full_response timed out");
    }

    #[tokio::test]
    async fn byte_stream_large_bidirectional_transfer_exceeding_window() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        tokio::time::timeout(Duration::from_secs(10), async {
            // Configure BOTH client and server with small 64 KiB windows and
            // 16 KiB max packet sizes so 256 KiB full-duplex transfers provably
            // exercise multiple packet splits and SSH_MSG_CHANNEL_WINDOW_ADJUST
            // cycles in both directions.
            let (target, server) =
                spawn_strict_host_with_window(10, Some(64 * 1024), Some(16 * 1024)).await;
            let client_cfg = Arc::new(client::Config {
                keepalive_interval: Some(KEEPALIVE_INTERVAL),
                keepalive_max: 3,
                nodelay: true,
                window_size: 64 * 1024,
                maximum_packet_size: 16 * 1024,
                ..Default::default()
            });
            let session = Session::connect_keyless_with_config(
                &target,
                &AuthRegistry::loopback_for_test(),
                client_cfg,
            )
            .await
            .unwrap();

            let payload: Vec<u8> = (0..(256 * 1024)).map(|i| (i % 251) as u8).collect();
            let stream = session.open_command("echo-stream").await.unwrap();
            let (mut reader, mut writer) = tokio::io::split(stream);

            let expected = payload.clone();
            let write_task = tokio::spawn(async move {
                writer.write_all(&payload).await.unwrap();
                writer.flush().await.unwrap();
                writer.shutdown().await.unwrap();
                writer
            });

            let mut received = Vec::with_capacity(expected.len());
            let mut chunk = [0u8; 4093]; // prime-sized chunks exercise read_buf partial slicing
            while received.len() < expected.len() {
                let n = reader.read(&mut chunk).await.unwrap();
                assert!(n > 0, "unexpected EOF after {} bytes", received.len());
                received.extend_from_slice(&chunk[..n]);
            }
            assert_eq!(received.len(), expected.len());
            assert_eq!(received, expected);

            let writer = write_task.await.unwrap();
            drop(reader);
            drop(writer);
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        })
        .await
        .expect("byte_stream_large_bidirectional_transfer_exceeding_window timed out");
    }

    #[tokio::test]
    async fn byte_stream_drop_outside_tokio_runtime_closes_channel() {
        tokio::time::timeout(Duration::from_secs(10), async {
            let (target, server) = spawn_strict_host(10).await;
            let session = Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap();

            let stream = session.open_command("hang").await.unwrap();
            server
                .wait_until(|st| st.open_exec_handles.lock().unwrap().len() == 1)
                .await;

            std::thread::spawn(move || {
                assert!(
                    tokio::runtime::Handle::try_current().is_err(),
                    "test thread must have no active Tokio runtime"
                );
                drop(stream);
            })
            .join()
            .expect("dropping ByteStream outside Tokio runtime must not panic");

            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        })
        .await
        .expect("byte_stream_drop_outside_tokio_runtime_closes_channel timed out");
    }

    #[tokio::test]
    async fn byte_stream_interleaved_channel_messages_yields_exact_stdout_and_eof() {
        use tokio::io::AsyncReadExt;

        tokio::time::timeout(Duration::from_secs(10), async {
            let (target, server) = spawn_strict_host(10).await;
            let session = Session::connect_keyless(&target, &AuthRegistry::loopback_for_test())
                .await
                .unwrap();

            let mut stream = session.open_command("interleaved").await.unwrap();
            let mut out = Vec::new();
            let mut small = [0u8; 3];
            loop {
                let n = stream.read(&mut small).await.unwrap();
                if n == 0 {
                    break;
                }
                out.extend_from_slice(&small[..n]);
            }
            assert_eq!(out, b"hello world!");
            // Subsequent read after EOF must cleanly stay at 0 bytes.
            assert_eq!(stream.read(&mut small).await.unwrap(), 0);

            drop(stream);
            server.wait_until(|st| st.active_session_count() == 0).await;
            wait_for_full_permits(&session).await;
        })
        .await
        .expect("byte_stream_interleaved_channel_messages_yields_exact_stdout_and_eof timed out");
    }

    #[tokio::test]
    #[ignore = "opt-in live Tailscale SSH verification via KITE_LIVE_SSH_TARGETS"]
    async fn live_tailscale_ssh_connect_exec_and_tunnel_fallback() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let raw = std::env::var("KITE_LIVE_SSH_TARGETS")
            .expect("set KITE_LIVE_SSH_TARGETS=user@host[:port],...");
        for entry in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            let (user, host_port) = entry.split_once('@').expect("expected user@host[:port]");
            let (host, port) = match host_port.rsplit_once(':') {
                Some((h, p)) => (h.to_owned(), p.parse::<u16>().unwrap()),
                None => (host_port.to_owned(), 22),
            };
            let target = Target {
                host: host.clone(),
                port,
                username: user.to_owned(),
            };
            let session = Session::connect_keyless(&target, &AuthRegistry::default())
                .await
                .unwrap_or_else(|e| panic!("connect {entry} failed: {e}"));
            let out = session.exec("hostname", b"").await.unwrap();
            assert_eq!(out.exit_status, Some(0));
            let name = String::from_utf8_lossy(&out.stdout).trim().to_owned();
            assert!(!name.is_empty());

            // Verify open_tunnel works against loopback ACP/Sunshine over Tailscale SSH.
            let mut stream = session
                .open_tunnel("127.0.0.1", 49940)
                .await
                .unwrap_or_else(|e| panic!("open_tunnel on {entry} failed: {e}"));
            stream
                .write_all(b"GET /acp HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                .await
                .unwrap();
            stream.flush().await.unwrap();
            let mut head = [0u8; 8];
            stream.read_exact(&mut head).await.unwrap();
            assert_eq!(&head, b"HTTP/1.1");
            let _ = stream.shutdown().await;
            println!("LIVE_TAILSCALE_OK target={entry} hostname={name} tunnel_http=HTTP/1.1");
        }
    }
}
