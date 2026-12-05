//! Keyless SSH client for kite authenticated by `kite-auth` transport identity providers.
//!
//! Peer authorization is enforced before the SSH handshake via [`AuthRegistry`]
//! (`TailscaleIdentityProvider` by default). Authenticated connections use RFC 4252
//! `none` userauth without client SSH key pairs or interactive host-fingerprint prompts.

use std::net::IpAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;

pub use kite_auth::{AuthRegistry, LoopbackTestProvider, SshIdentityProvider, SshPeerContext};

use russh::client::{self, Handle};
use russh::keys::PublicKeyOrCertificate;
use russh::{ChannelMsg, Disconnect};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(15);
const MAX_EXEC_OUTPUT: usize = 4 * 1024 * 1024;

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
    #[error("peer {host} ({peer_ip}) is not authorized by any configured kite-auth provider")]
    UnauthorizedPeer { host: String, peer_ip: IpAddr },
    #[error("server rejected keyless authentication for {0}")]
    AuthRejected(String),
    #[error("server refused to run the command")]
    ExecRejected,
    #[error("command output exceeded the size limit")]
    OutputTooLarge,
    #[error("timed out while {0}")]
    Timeout(&'static str),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Protocol(#[from] russh::Error),
}

/// An authenticated SSH connection.
pub struct Session {
    handle: Handle<TransportAuthHandler>,
}

impl Session {
    /// Connects and authenticates via [`AuthRegistry::default`].
    pub async fn connect(target: &Target) -> Result<Self, SshError> {
        Self::connect_with_auth(target, &AuthRegistry::default()).await
    }

    /// Connects with an explicit [`AuthRegistry`] policy, rejecting unauthorized peers
    /// before starting the SSH handshake and authenticating strictly via RFC 4252 `none`.
    pub async fn connect_with_auth(target: &Target, auth: &AuthRegistry) -> Result<Self, SshError> {
        let config = Arc::new(client::Config {
            keepalive_interval: Some(KEEPALIVE_INTERVAL),
            keepalive_max: 3,
            nodelay: true,
            ..Default::default()
        });

        let socket = tokio::time::timeout(
            CONNECT_TIMEOUT,
            TcpStream::connect((target.host.as_str(), target.port)),
        )
        .await
        .map_err(|_| SshError::Timeout("connecting"))??;
        let peer_ip = socket.peer_addr()?.ip();
        if config.nodelay {
            let _ = socket.set_nodelay(true);
        }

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

        let connecting = client::connect_stream(config, socket, TransportAuthHandler);
        let mut handle = tokio::time::timeout(CONNECT_TIMEOUT, connecting)
            .await
            .map_err(|_| SshError::Timeout("connecting"))??;

        let auth_result = tokio::time::timeout(
            CONNECT_TIMEOUT,
            handle.authenticate_none(target.username.clone()),
        )
        .await
        .map_err(|_| SshError::Timeout("authenticating"))??;
        if !auth_result.success() {
            return Err(SshError::AuthRejected(target.username.clone()));
        }

        Ok(Self { handle })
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

/// Minimal SSH client handler for transport-authenticated peers.
///
/// Peer identity is already cryptographically verified by the `kite-auth` provider
/// (e.g., Tailscale WireGuard) before the SSH handshake starts.
struct TransportAuthHandler;

impl client::Handler for TransportAuthHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        _server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::{Algorithm, PrivateKey};
    use russh::server::{self, Auth, Msg, Session as ServerSession};
    use russh::{Channel, ChannelId};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tokio::net::TcpListener;

    #[derive(Clone)]
    struct MockSshHost {
        accept_none: bool,
        saw_none_auth: Arc<AtomicBool>,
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

    async fn spawn_mock_host(accept_none: bool) -> (Target, Arc<AtomicBool>) {
        let saw_none_auth = Arc::new(AtomicBool::new(false));
        let handler = MockSshHost {
            accept_none,
            saw_none_auth: saw_none_auth.clone(),
        };
        let host_key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).unwrap();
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
        (
            Target {
                host: "127.0.0.1".into(),
                port,
                username: "kite".into(),
            },
            saw_none_auth,
        )
    }

    #[tokio::test]
    async fn default_registry_rejects_loopback_peer_before_ssh_handshake() {
        let (target, saw_none_auth) = spawn_mock_host(true).await;

        let err = Session::connect(&target)
            .await
            .err()
            .expect("default registry must reject 127.0.0.1");
        assert!(matches!(
            err,
            SshError::UnauthorizedPeer { ref host, peer_ip }
                if host == "127.0.0.1" && peer_ip.is_loopback()
        ));
        assert!(!saw_none_auth.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn loopback_test_registry_authenticates_with_none_and_executes_commands() {
        let (target, saw_none_auth) = spawn_mock_host(true).await;
        let auth = AuthRegistry::loopback_for_test();

        let session = Session::connect_with_auth(&target, &auth)
            .await
            .expect("loopback_for_test should authenticate via auth_none");
        assert!(saw_none_auth.load(Ordering::SeqCst));
        let out = session.exec("echo ok", b"").await.unwrap();
        assert_eq!(out.stdout, b"echo ok");
        assert_eq!(out.exit_status, Some(0));
    }

    #[tokio::test]
    async fn loopback_test_registry_reports_auth_rejected_when_server_rejects_none() {
        let (target, saw_none_auth) = spawn_mock_host(false).await;
        let auth = AuthRegistry::loopback_for_test();

        let err = Session::connect_with_auth(&target, &auth)
            .await
            .err()
            .expect("server rejecting auth_none must return AuthRejected");
        assert!(matches!(err, SshError::AuthRejected(ref user) if user == "kite"));
        assert!(saw_none_auth.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn empty_registry_rejects_peer_with_unauthorized_peer() {
        let (target, saw_none_auth) = spawn_mock_host(true).await;

        let err = Session::connect_with_auth(&target, &AuthRegistry::empty())
            .await
            .err()
            .expect("empty registry must reject all peers");
        assert!(matches!(
            err,
            SshError::UnauthorizedPeer { ref host, peer_ip }
                if host == "127.0.0.1" && peer_ip.is_loopback()
        ));
        assert!(!saw_none_auth.load(Ordering::SeqCst));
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
            let session = Session::connect(&target)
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
