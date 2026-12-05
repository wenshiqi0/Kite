import { isIPv4, isIPv6 } from "node:net";
import type { ObjectValue, RpcMessage } from "@kite/protocol";
import type { AcpClient, AcpServerAuthenticator } from "@kite/runtime/acp";

export interface TokenPeer {
  auth?: "token";
  url: string;
  tokenFile: string;
  sshTarget?: string;
}

export interface MeshPeer {
  auth: string;
  host?: string;
  port?: number;
  url?: string;
  identities?: readonly string[];
  options?: ObjectValue;
}

export type Peer = TokenPeer | MeshPeer;

export function isTokenPeer(peer: Peer): peer is TokenPeer {
  return peer.auth === undefined || peer.auth === "token";
}

export interface AuthContext {
  tailscaleSocket?: string;
  discover?: boolean;
  providerOptions?: Readonly<Record<string, ObjectValue>>;
}

export interface PeerCatalog {
  file: string;
  explicitFile: boolean;
  tailscaleSocket?: string;
  discover: boolean;
  providerOptions?: Readonly<Record<string, ObjectValue>>;
}

export interface ServerAuthResolveOptions {
  bestEffort?: boolean;
  tailscaleSocket?: string;
  allowLogins?: readonly string[];
  allowTags?: readonly string[];
  providerOptions?: ObjectValue;
}

export interface ResolvedServerAuth {
  hostname: string;
  defaultPort: number;
  authenticator: AcpServerAuthenticator;
}

export interface DiscoveredPeer {
  name: string;
  peer: MeshPeer;
  identities?: readonly string[];
}

export interface MeshAuthProvider {
  readonly id: string;
  resolveServerAuthenticator(
    options: ServerAuthResolveOptions,
  ): Promise<ResolvedServerAuth | undefined>;
  parsePeerConfig(name: string, row: ObjectValue, context: AuthContext): MeshPeer;
  resolveImplicitPeer(
    name: string,
    context: AuthContext,
    signal?: AbortSignal,
  ): Promise<MeshPeer | undefined>;
  discoverPeers(context: AuthContext, signal?: AbortSignal): Promise<DiscoveredPeer[]>;
  connectPeer(
    peer: MeshPeer,
    receive: (message: RpcMessage) => void,
    signal?: AbortSignal,
  ): Promise<AcpClient>;
}

export function normalizeIp(address: string): string {
  const trimmed = address.trim();
  const unbracketed =
    trimmed.startsWith("[") && trimmed.endsWith("]") ? trimmed.slice(1, -1) : trimmed;
  const zoneIndex = unbracketed.indexOf("%");
  const clean = (zoneIndex >= 0 ? unbracketed.slice(0, zoneIndex) : unbracketed).toLowerCase();
  if (clean.startsWith("::ffff:")) {
    const v4 = clean.slice(7);
    if (isIPv4(v4)) return v4;
  }
  return clean;
}

export function formatUrlHost(address: string): string {
  const ip = normalizeIp(address);
  return isIPv6(ip) ? `[${ip}]` : ip;
}

export function normalizeDnsName(name: string): string {
  return name.trim().toLowerCase().replace(/\.+$/, "");
}
