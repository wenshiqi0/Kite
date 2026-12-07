//! SSH client for kite with `kite-auth` keyless-first transport authentication
//! and strict `ssh-ed25519` public-key + host-fingerprint fallback.
//!
//! Peers authorized by [`AuthRegistry`] (`TailscaleIdentityProvider` by default)
//! attempt RFC 4252 `none` userauth first without requiring a pre-pinned host key.
//! If the peer is not authorized for `none` auth, or if the server rejects `none`
//! auth (for example, standard `sshd` over a Tailscale IP), kite strictly verifies
//! the server's presented host key against `trusted_host_key` before authenticating
//! with the client's `ssh-ed25519` private key.

use std::net::IpAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;

pub use kite_auth::{AuthRegistry, LoopbackTestProvider, SshIdentityProvider, SshPeerContext};

use russh::client::{self, Handle};
use russh::keys::ssh_key::LineEnding;
use russh::keys::{
    Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate,
};
use russh::{ChannelMsg, Disconnect};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(15);
const MAX_EXEC_OUTPUT: usize = 4 * 1024 * 1024;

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
    handle: Handle<HostKeyHandler>,
    host_key: PublicKey,
}

impl Session {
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
        let handler = HostKeyHandler {
            trusted: trusted.clone(),
            presented: presented.clone(),
            allow_unpinned_host_key: allow_unpinned_host_key.clone(),
        };

        let connecting = client::connect_stream(config, socket, handler);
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
                return Ok(Self { handle, host_key });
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

        Ok(Self { handle, host_key })
    }

    /// Connects strictly via `kite-auth` keyless `none` authentication with no public-key
    /// fallback, rejecting unauthorized peers before starting the SSH handshake.
    pub async fn connect_keyless(target: &Target, auth: &AuthRegistry) -> Result<Self, SshError> {
        let config = client_config();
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
        let handler = HostKeyHandler {
            trusted: None,
            presented: presented.clone(),
            allow_unpinned_host_key: Arc::new(AtomicBool::new(true)),
        };

        let connecting = client::connect_stream(config, socket, handler);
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

        Ok(Self { handle, host_key })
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

    async fn exec_inner(&self, command: &str, stdin: &[u8]) -> Result<ExecOutput, SshError> {
        let mut channel = self.handle.channel_open_session().await?;
        channel.exec(true, command).await?;
        if !stdin.is_empty() {
            channel.data_bytes(stdin.to_vec()).await?;
        }
        channel.eof().await?;

        let mut output = ExecOutput::default();
        while let Some(msg) = channel.wait().await {
            match msg {
                ChannelMsg::Data { data } => output.stdout.extend_from_slice(&data),
                ChannelMsg::ExtendedData { data, ext: 1 } => output.stderr.extend_from_slice(&data),
                ChannelMsg::ExitStatus { exit_status } => output.exit_status = Some(exit_status),
                ChannelMsg::Failure => return Err(SshError::ExecRejected),
                _ => {}
            }
            if output.stdout.len() + output.stderr.len() > MAX_EXEC_OUTPUT {
                let _ = channel.close().await;
                return Err(SshError::OutputTooLarge);
            }
        }
        Ok(output)
    }

    pub fn is_closed(&self) -> bool {
        self.handle.is_closed()
    }

    pub async fn open_command(&self, command: &str) -> Result<ByteStream, SshError> {
        tokio::time::timeout(CONNECT_TIMEOUT, async {
            let channel = self.handle.channel_open_session().await?;
            channel.exec(true, command).await?;
            Ok(ByteStream {
                inner: channel.into_stream(),
            })
        })
        .await
        .map_err(|_| SshError::Timeout("opening command channel"))?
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
            match self
                .handle
                .channel_open_direct_tcpip(host, u32::from(port), "127.0.0.1", 0)
                .await
            {
                Ok(channel) => Ok(ByteStream {
                    inner: channel.into_stream(),
                }),
                // Tailscale SSH disables `direct-tcpip` channels by default while allowing `exec`.
                Err(russh::Error::ChannelOpenFailure(_)) => {
                    let cmd = tcp_bridge_command(host, port);
                    let channel = self.handle.channel_open_session().await?;
                    channel.exec(true, cmd).await?;
                    Ok(ByteStream {
                        inner: channel.into_stream(),
                    })
                }
                Err(err) => Err(err.into()),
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

/// An owned SSH exec/direct-tcpip stream. Dropping it closes its channel.
pub struct ByteStream {
    inner: russh::ChannelStream<client::Msg>,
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
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for ByteStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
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
