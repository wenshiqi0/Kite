//! Built-in Tailscale WireGuard transport identity provider.

use std::net::IpAddr;

use crate::{SshIdentityProvider, SshPeerContext};

/// Built-in [`SshIdentityProvider`] for Tailscale SSH peers.
///
/// Authorizes RFC 4252 `none` pre-authentication only when the connected socket
/// peer address falls within Tailscale's WireGuard CGNAT (`100.64.0.0/10`) or
/// ULA (`fd7a:115c:a1e0::/48`) address ranges.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct TailscaleIdentityProvider;

impl SshIdentityProvider for TailscaleIdentityProvider {
    fn id(&self) -> &'static str {
        "tailscale"
    }

    fn allows_ssh_none_auth(&self, peer: &SshPeerContext<'_>) -> bool {
        is_tailscale_ip(peer.peer_ip)
    }
}

/// Returns `true` only for Tailscale WireGuard peer addresses (`100.64.0.0/10`
/// and `fd7a:115c:a1e0::/48`, including IPv4-mapped IPv6).
pub fn is_tailscale_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, _, _] = v4.octets();
            a == 100 && (b & 0xc0) == 64
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_tailscale_ip(IpAddr::V4(v4));
            }
            let [s0, s1, s2, ..] = v6.segments();
            s0 == 0xfd7a && s1 == 0x115c && s2 == 0xa1e0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_tailscale_ipv4_range_boundaries() {
        assert!(is_tailscale_ip("100.64.0.0".parse().unwrap()));
        assert!(is_tailscale_ip("100.64.0.1".parse().unwrap()));
        assert!(is_tailscale_ip("100.78.81.1".parse().unwrap()));
        assert!(is_tailscale_ip("100.127.255.254".parse().unwrap()));
        assert!(is_tailscale_ip("100.127.255.255".parse().unwrap()));

        assert!(!is_tailscale_ip("100.63.255.255".parse().unwrap()));
        assert!(!is_tailscale_ip("100.128.0.0".parse().unwrap()));
        assert!(!is_tailscale_ip("100.128.0.1".parse().unwrap()));
        assert!(!is_tailscale_ip("127.0.0.1".parse().unwrap()));
        assert!(!is_tailscale_ip("192.168.1.5".parse().unwrap()));
        assert!(!is_tailscale_ip("10.0.0.1".parse().unwrap()));
    }

    #[test]
    fn recognizes_tailscale_ipv6_and_mapped_boundaries() {
        assert!(is_tailscale_ip("::ffff:100.64.0.0".parse().unwrap()));
        assert!(is_tailscale_ip("::ffff:100.68.73.90".parse().unwrap()));
        assert!(is_tailscale_ip("::ffff:100.127.255.255".parse().unwrap()));
        assert!(is_tailscale_ip("fd7a:115c:a1e0::".parse().unwrap()));
        assert!(is_tailscale_ip(
            "fd7a:115c:a1e0::d031:5102".parse().unwrap()
        ));
        assert!(is_tailscale_ip(
            "fd7a:115c:a1e0:ffff:ffff:ffff:ffff:ffff".parse().unwrap()
        ));

        assert!(!is_tailscale_ip("::ffff:100.63.255.255".parse().unwrap()));
        assert!(!is_tailscale_ip("::ffff:100.128.0.0".parse().unwrap()));
        assert!(!is_tailscale_ip("::ffff:127.0.0.1".parse().unwrap()));
        assert!(!is_tailscale_ip("fd7a:115c:a1df::1".parse().unwrap()));
        assert!(!is_tailscale_ip("fd7a:115c:a1e1::1".parse().unwrap()));
        assert!(!is_tailscale_ip("::1".parse().unwrap()));
        assert!(!is_tailscale_ip("fe80::1".parse().unwrap()));
    }

    #[test]
    fn provider_delegates_to_tailscale_peer_ip_check() {
        let provider = TailscaleIdentityProvider;
        assert_eq!(provider.id(), "tailscale");

        let allowed = SshPeerContext {
            host: "wen-mini",
            port: 22,
            peer_ip: "100.78.81.1".parse().unwrap(),
            username: "kite",
        };
        let denied = SshPeerContext {
            host: "wen-mini",
            port: 22,
            peer_ip: "192.168.1.20".parse().unwrap(),
            username: "kite",
        };

        assert!(provider.allows_ssh_none_auth(&allowed));
        assert!(!provider.allows_ssh_none_auth(&denied));
    }
}
