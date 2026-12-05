//! Transport-layer identity providers and SSH pre-authentication policy for kite.
//!
//! This crate decouples `kite-ssh` from any specific mesh or identity vendor.
//! [`AuthRegistry::default`] enables [`TailscaleIdentityProvider`] out of the box,
//! while additional or custom [`SshIdentityProvider`] implementations can be composed
//! via [`AuthRegistry::with_providers`].

pub mod tailscale;

use std::fmt;
use std::net::IpAddr;
use std::sync::Arc;

pub use tailscale::{TailscaleIdentityProvider, is_tailscale_ip};

/// Peer connection metadata evaluated by [`SshIdentityProvider`] implementations.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SshPeerContext<'a> {
    pub host: &'a str,
    pub port: u16,
    pub peer_ip: IpAddr,
    pub username: &'a str,
}

/// Transport-layer identity provider that authorizes pre-authenticated SSH peers.
///
/// Providers must only return `true` from [`Self::allows_ssh_none_auth`] when the
/// underlying transport already cryptographically authenticates the client and peer.
pub trait SshIdentityProvider: Send + Sync {
    /// Stable lowercase identifier for this provider (for example, `"tailscale"`).
    fn id(&self) -> &'static str;

    /// Returns `true` when the transport layer already cryptographically authenticates
    /// the client to `peer` so RFC 4252 `none` userauth is authorized.
    fn allows_ssh_none_auth(&self, peer: &SshPeerContext<'_>) -> bool;
}

/// Test/local-QA identity provider that authorizes loopback (`127.0.0.1` / `::1`) peers.
///
/// Never enabled in [`AuthRegistry::default`]; intended solely for isolated in-process
/// tests and local loopback fixtures via [`AuthRegistry::loopback_for_test`].
#[derive(Debug, Default, Clone, Copy)]
pub struct LoopbackTestProvider;

impl SshIdentityProvider for LoopbackTestProvider {
    fn id(&self) -> &'static str {
        "loopback-test"
    }

    fn allows_ssh_none_auth(&self, peer: &SshPeerContext<'_>) -> bool {
        peer.peer_ip.is_loopback()
    }
}

/// Ordered registry of [`SshIdentityProvider`] instances used to decide SSH auth policy.
#[derive(Clone)]
pub struct AuthRegistry {
    providers: Arc<[Arc<dyn SshIdentityProvider>]>,
}

impl Default for AuthRegistry {
    /// Returns the default registry with [`TailscaleIdentityProvider`] enabled.
    fn default() -> Self {
        Self::with_providers([Arc::new(TailscaleIdentityProvider) as Arc<dyn SshIdentityProvider>])
    }
}

impl fmt::Debug for AuthRegistry {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let ids: Vec<&'static str> = self.providers.iter().map(|p| p.id()).collect();
        f.debug_struct("AuthRegistry")
            .field("providers", &ids)
            .finish()
    }
}

impl AuthRegistry {
    /// Returns an empty registry with no transport identity providers (denies all peers).
    pub fn empty() -> Self {
        Self {
            providers: Arc::from([]),
        }
    }

    /// Returns a registry with [`LoopbackTestProvider`] enabled for isolated loopback tests.
    pub fn loopback_for_test() -> Self {
        Self::with_providers([Arc::new(LoopbackTestProvider) as Arc<dyn SshIdentityProvider>])
    }

    /// Builds a registry from an ordered collection of providers.
    pub fn with_providers<I>(providers: I) -> Self
    where
        I: IntoIterator<Item = Arc<dyn SshIdentityProvider>>,
    {
        Self {
            providers: providers.into_iter().collect::<Vec<_>>().into(),
        }
    }

    /// Returns the registered providers in evaluation order.
    pub fn providers(&self) -> &[Arc<dyn SshIdentityProvider>] {
        &self.providers
    }

    /// Returns the identifier of the first provider that authorizes `none` auth for `peer`.
    pub fn matching_provider_id(&self, peer: &SshPeerContext<'_>) -> Option<&'static str> {
        self.providers
            .iter()
            .find(|provider| provider.allows_ssh_none_auth(peer))
            .map(|provider| provider.id())
    }

    /// Returns `true` if any registered provider authorizes `none` auth for `peer`.
    pub fn allows_ssh_none_auth(&self, peer: &SshPeerContext<'_>) -> bool {
        self.matching_provider_id(peer).is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct CustomMeshProvider {
        allowed_username: &'static str,
    }

    impl SshIdentityProvider for CustomMeshProvider {
        fn id(&self) -> &'static str {
            "custom-mesh"
        }

        fn allows_ssh_none_auth(&self, peer: &SshPeerContext<'_>) -> bool {
            peer.username == self.allowed_username && peer.peer_ip.is_loopback()
        }
    }

    fn peer<'a>(ip: &str, username: &'a str) -> SshPeerContext<'a> {
        SshPeerContext {
            host: "test.internal",
            port: 22,
            peer_ip: ip.parse().unwrap(),
            username,
        }
    }

    #[test]
    fn default_registry_enables_tailscale_by_default() {
        let registry = AuthRegistry::default();
        let ts_peer = peer("100.78.81.1", "kite");
        let local_peer = peer("127.0.0.1", "kite");

        assert_eq!(registry.matching_provider_id(&ts_peer), Some("tailscale"));
        assert!(registry.allows_ssh_none_auth(&ts_peer));

        assert_eq!(registry.matching_provider_id(&local_peer), None);
        assert!(!registry.allows_ssh_none_auth(&local_peer));
    }

    #[test]
    fn empty_registry_disables_all_transport_providers() {
        let registry = AuthRegistry::empty();
        let ts_peer = peer("100.78.81.1", "kite");

        assert!(registry.providers().is_empty());
        assert_eq!(registry.matching_provider_id(&ts_peer), None);
        assert!(!registry.allows_ssh_none_auth(&ts_peer));
    }

    #[test]
    fn loopback_for_test_authorizes_loopback_peers_only() {
        let registry = AuthRegistry::loopback_for_test();
        let v4_loopback = peer("127.0.0.1", "kite");
        let v6_loopback = peer("::1", "kite");
        let ts_peer = peer("100.78.81.1", "kite");

        assert_eq!(
            registry.matching_provider_id(&v4_loopback),
            Some("loopback-test")
        );
        assert!(registry.allows_ssh_none_auth(&v4_loopback));
        assert_eq!(
            registry.matching_provider_id(&v6_loopback),
            Some("loopback-test")
        );
        assert!(registry.allows_ssh_none_auth(&v6_loopback));
        assert_eq!(registry.matching_provider_id(&ts_peer), None);
        assert!(!registry.allows_ssh_none_auth(&ts_peer));
    }

    #[test]
    fn custom_provider_can_be_composed_with_builtin_providers() {
        let registry = AuthRegistry::with_providers([
            Arc::new(TailscaleIdentityProvider) as Arc<dyn SshIdentityProvider>,
            Arc::new(CustomMeshProvider {
                allowed_username: "mesh-user",
            }),
        ]);

        let ts_peer = peer("fd7a:115c:a1e0::d031:5102", "anyone");
        let custom_match = peer("127.0.0.1", "mesh-user");
        let custom_mismatch = peer("127.0.0.1", "other-user");

        assert_eq!(registry.matching_provider_id(&ts_peer), Some("tailscale"));
        assert_eq!(
            registry.matching_provider_id(&custom_match),
            Some("custom-mesh")
        );
        assert!(registry.allows_ssh_none_auth(&custom_match));
        assert_eq!(registry.matching_provider_id(&custom_mismatch), None);
        assert!(!registry.allows_ssh_none_auth(&custom_mismatch));
    }
}
