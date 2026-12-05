import { existsSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { isIPv4, isIPv6 } from "node:net";
import {
  array,
  boolean,
  check,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  type RpcMessage,
  string,
} from "@kite/protocol";
import { acpLimit } from "@kite/protocol/acp";
import {
  type AcpClient,
  type AcpClientAuthenticator,
  type AcpRemoteAddress,
  type AcpServerAuthenticator,
  connectAcp,
} from "@kite/runtime/acp";
import {
  type AuthContext,
  type DiscoveredPeer,
  formatUrlHost,
  type MeshAuthProvider,
  type MeshPeer,
  normalizeDnsName,
  normalizeIp,
  type ResolvedServerAuth,
  type ServerAuthResolveOptions,
} from "./types";

export { formatUrlHost, normalizeDnsName, normalizeIp };

export const ACP_DEFAULT_TAILSCALE_PORT = 49940;
const LOCALAPI_LIMIT = 512 * 1024;
const MOBILE_OS = new Set(["android", "ios", "ipados", "tvos", "watchos"]);

export interface TailscalePolicy {
  allowLogins?: readonly string[];
  allowTags?: readonly string[];
  allowSelfNode?: boolean;
}

export interface TailscaleSelf {
  id: string;
  hostName: string;
  dnsName: string;
  shortName: string;
  userId: number;
  ips: string[];
  preferredIp?: string;
  tags: string[];
}

export interface TailscalePeerNode {
  id: string;
  hostName: string;
  dnsName: string;
  shortName: string;
  os: string;
  userId: number;
  ips: string[];
  preferredIp?: string;
  online: boolean;
  tags: string[];
}

export interface TailscaleStatus {
  self: TailscaleSelf;
  peers: TailscalePeerNode[];
  users: Map<number, string>;
}

export interface TailscaleWhoIs {
  dnsName: string;
  computedName: string;
  userId: number;
  loginName: string;
  tags: string[];
  addresses: string[];
}

export interface TailscalePeer extends MeshPeer {
  auth: "tailscale";
  allowLogins?: string[];
  allowTags?: string[];
  socketPath?: string;
  allowLoopbackForTest?: boolean;
}

export interface TailscaleServerAuthOptions {
  socketPath?: string;
  policy?: TailscalePolicy;
  verify?: (remoteIp: string, remotePort: number) => Promise<boolean>;
  allowLoopbackForTest?: boolean;
}

export interface TailscaleClientAuthOptions {
  allowLoopbackForTest?: boolean;
}

function expandIpv6Groups(ip: string): number[] | undefined {
  if (!isIPv6(ip)) return undefined;
  let working = ip;
  const lastColon = working.lastIndexOf(":");
  if (lastColon >= 0 && working.includes(".")) {
    const v4 = working.slice(lastColon + 1);
    if (!isIPv4(v4)) return undefined;
    const octets = v4.split(".").map((part) => Number(part));
    const hi = ((octets[0] ?? 0) << 8) | (octets[1] ?? 0);
    const lo = ((octets[2] ?? 0) << 8) | (octets[3] ?? 0);
    working = `${working.slice(0, lastColon)}:${hi.toString(16)}:${lo.toString(16)}`;
  }
  const halves = working.split("::");
  if (halves.length > 2) return undefined;
  const parsePart = (part: string): number[] | undefined => {
    if (!part) return [];
    const groups = part.split(":");
    const values: number[] = [];
    for (const group of groups) {
      if (!/^[0-9a-f]{1,4}$/i.test(group)) return undefined;
      values.push(Number.parseInt(group, 16));
    }
    return values;
  };
  const left = parsePart(halves[0] ?? "");
  if (!left) return undefined;
  if (halves.length === 1) return left.length === 8 ? left : undefined;
  const right = parsePart(halves[1] ?? "");
  if (!right || left.length + right.length >= 8) return undefined;
  const zeros = new Array<number>(8 - left.length - right.length).fill(0);
  return [...left, ...zeros, ...right];
}

/** True only for Tailscale WireGuard addresses: 100.64.0.0/10 and fd7a:115c:a1e0::/48. */
export function isTailscaleIp(address: string): boolean {
  const ip = normalizeIp(address);
  if (isIPv4(ip)) {
    const octets = ip.split(".").map((part) => Number(part));
    const first = octets[0] ?? -1,
      second = octets[1] ?? -1;
    return first === 100 && (second & 0xc0) === 64;
  }
  const groups = expandIpv6Groups(ip);
  return (
    groups !== undefined && groups[0] === 0xfd7a && groups[1] === 0x115c && groups[2] === 0xa1e0
  );
}

export function shortDnsLabel(dnsName: string): string {
  const normalized = normalizeDnsName(dnsName);
  const dot = normalized.indexOf(".");
  return dot >= 0 ? normalized.slice(0, dot) : normalized;
}

export function isHostPeerOs(os: string): boolean {
  const normalized = os.trim().toLowerCase();
  return normalized.length > 0 && !MOBILE_OS.has(normalized);
}

export function defaultTailscaleSocket(): string {
  const env = process.env.KITE_TAILSCALE_SOCKET?.trim();
  if (env) return env;
  if (existsSync("/var/run/tailscale/tailscaled.sock")) return "/var/run/tailscale/tailscaled.sock";
  return "/run/tailscale/tailscaled.sock";
}

export function defaultTailscalePort(): number {
  const raw = process.env.KITE_ACP_TAILSCALE_PORT?.trim();
  if (!raw) return ACP_DEFAULT_TAILSCALE_PORT;
  const parsed = Number(raw);
  check(
    Number.isInteger(parsed) && parsed >= 1 && parsed <= 65535,
    "invalid KITE_ACP_TAILSCALE_PORT",
  );
  return parsed;
}

function nonNegativeInt(value: unknown): number {
  if (typeof value === "number" && Number.isSafeInteger(value) && value >= 0) return value;
  return 0;
}

function parseTags(value: unknown): string[] {
  if (value === null || value === undefined) return [];
  return array(value)
    .map((entry) => string(entry).trim().toLowerCase())
    .filter(Boolean);
}

function pickTailscaleIps(raw: unknown): { ips: string[]; preferredIp?: string } {
  if (raw === null || raw === undefined) return { ips: [] };
  const ips = array(raw)
    .map((entry) => normalizeIp(string(entry).split("/")[0] || ""))
    .filter((ip) => isTailscaleIp(ip));
  const ipv4 = ips.find((ip) => isIPv4(ip));
  const preferredIp = ipv4 ?? ips[0];
  return preferredIp ? { ips, preferredIp } : { ips };
}

async function localApiGet(
  path: string,
  options: { socketPath?: string; timeoutMs?: number; signal?: AbortSignal } = {},
): Promise<Json> {
  const socketPath = options.socketPath || defaultTailscaleSocket();
  const timeoutMs = options.timeoutMs ?? 2500;
  options.signal?.throwIfAborted();
  return new Promise<Json>((resolve, reject) => {
    const req = httpRequest(
      {
        socketPath,
        host: "local-tailscaled.sock",
        path,
        method: "GET",
        headers: { Accept: "application/json", Connection: "close" },
      },
      (res) => {
        const chunks: Buffer[] = [];
        let total = 0;
        res.on("data", (chunk: Buffer) => {
          total += chunk.byteLength;
          if (total > LOCALAPI_LIMIT) {
            req.destroy(new Error("Tailscale LocalAPI response exceeds limit"));
            return;
          }
          chunks.push(chunk);
        });
        res.on("error", reject);
        res.on("end", () => {
          cleanup();
          if (res.statusCode !== 200) {
            reject(new Error(`Tailscale LocalAPI HTTP ${res.statusCode ?? 0}`));
            return;
          }
          try {
            resolve(parse(Buffer.concat(chunks).toString("utf8")));
          } catch (error) {
            reject(error instanceof Error ? error : new Error("invalid Tailscale LocalAPI JSON"));
          }
        });
      },
    );
    const abort = () => req.destroy(new Error("Tailscale LocalAPI request aborted"));
    const timer = setTimeout(
      () => req.destroy(new Error("Tailscale LocalAPI timed out")),
      timeoutMs,
    );
    const cleanup = () => {
      clearTimeout(timer);
      options.signal?.removeEventListener("abort", abort);
    };
    options.signal?.addEventListener("abort", abort, { once: true });
    req.on("error", (error) => {
      cleanup();
      reject(error);
    });
    req.end();
  });
}

export async function tailscaleStatus(
  options: { socketPath?: string; timeoutMs?: number; signal?: AbortSignal } = {},
): Promise<TailscaleStatus> {
  const root = object(await localApiGet("/localapi/v0/status", options));
  check(optionalString(root.BackendState) === "Running", "Tailscale is not running");
  const selfRow = object(root.Self);
  const selfDns = normalizeDnsName(optionalString(selfRow.DNSName));
  const selfHost = optionalString(selfRow.HostName).trim();
  const selfIps = pickTailscaleIps(selfRow.TailscaleIPs);
  const self: TailscaleSelf = {
    id: optionalString(selfRow.ID),
    hostName: selfHost,
    dnsName: selfDns,
    shortName: shortDnsLabel(selfDns) || selfHost.toLowerCase(),
    userId: nonNegativeInt(selfRow.UserID),
    ips: selfIps.ips,
    ...(selfIps.preferredIp ? { preferredIp: selfIps.preferredIp } : {}),
    tags: parseTags(selfRow.Tags),
  };
  const users = new Map<number, string>();
  if (root.User !== null && root.User !== undefined) {
    for (const entry of Object.values(object(root.User))) {
      if (entry === null || entry === undefined) continue;
      const row = object(entry);
      const id = nonNegativeInt(row.ID);
      const login = optionalString(row.LoginName).trim().toLowerCase();
      if (id > 0 && login) users.set(id, login);
    }
  }
  const peers: TailscalePeerNode[] = [];
  if (root.Peer !== null && root.Peer !== undefined) {
    for (const entry of Object.values(object(root.Peer))) {
      if (entry === null || entry === undefined) continue;
      const row = object(entry);
      const dnsName = normalizeDnsName(optionalString(row.DNSName));
      const hostName = optionalString(row.HostName).trim();
      const picked = pickTailscaleIps(row.TailscaleIPs);
      peers.push({
        id: optionalString(row.ID),
        hostName,
        dnsName,
        shortName: shortDnsLabel(dnsName) || hostName.toLowerCase(),
        os: optionalString(row.OS).trim(),
        userId: nonNegativeInt(row.UserID),
        ips: picked.ips,
        ...(picked.preferredIp ? { preferredIp: picked.preferredIp } : {}),
        online: row.Online === true ? boolean(row.Online) : false,
        tags: parseTags(row.Tags),
      });
    }
  }
  return { self, peers, users };
}

export async function tailscaleWhoIs(
  remoteIp: string,
  remotePort: number,
  options: {
    socketPath?: string;
    timeoutMs?: number;
    signal?: AbortSignal;
    allowLoopbackForTest?: boolean;
  } = {},
): Promise<TailscaleWhoIs> {
  const ip = normalizeIp(remoteIp);
  check(
    isTailscaleIp(ip) || (options.allowLoopbackForTest === true && ip === "127.0.0.1"),
    "ACP caller is not on a Tailscale address",
  );
  check(
    Number.isInteger(remotePort) && remotePort >= 1 && remotePort <= 65535,
    "invalid ACP caller port",
  );
  const addr = `${formatUrlHost(ip)}:${remotePort}`;
  const root = object(
    await localApiGet(`/localapi/v0/whois?addr=${encodeURIComponent(addr)}`, options),
  );
  const node = object(root.Node);
  const profile =
    root.UserProfile === null || root.UserProfile === undefined ? {} : object(root.UserProfile);
  const dnsName = normalizeDnsName(optionalString(node.Name));
  const computedName = optionalString(node.ComputedName).trim() || shortDnsLabel(dnsName);
  const addresses = pickTailscaleIps(node.Addresses).ips;
  const userId = nonNegativeInt(profile.ID) || nonNegativeInt(node.User);
  const loginName = optionalString(profile.LoginName).trim().toLowerCase();
  return {
    dnsName,
    computedName,
    userId,
    loginName,
    tags: parseTags(node.Tags),
    addresses,
  };
}

function normalizedList(values: readonly string[] | undefined): string[] {
  return (values ?? []).map((item) => item.trim().toLowerCase()).filter(Boolean);
}

export function authorizeTailscaleCaller(
  self: TailscaleSelf,
  caller: TailscaleWhoIs,
  policy: TailscalePolicy = {},
): boolean {
  if (!policy.allowSelfNode && self.dnsName && caller.dnsName === self.dnsName) return false;
  const allowLogins = normalizedList(policy.allowLogins);
  const allowTags = normalizedList(policy.allowTags);
  if (caller.tags.length > 0) {
    return allowTags.some((tag) => caller.tags.includes(tag));
  }
  if (allowLogins.length > 0 || allowTags.length > 0) {
    return Boolean(caller.loginName && allowLogins.includes(caller.loginName));
  }
  return self.userId > 0 && caller.userId === self.userId;
}

export function authorizeTailscalePeerNode(
  self: TailscaleSelf,
  peer: TailscalePeerNode,
  users: ReadonlyMap<number, string>,
  policy: TailscalePolicy = {},
): boolean {
  if (!peer.online || !peer.preferredIp) return false;
  if (!policy.allowSelfNode && self.dnsName && peer.dnsName === self.dnsName) return false;
  const allowLogins = normalizedList(policy.allowLogins);
  const allowTags = normalizedList(policy.allowTags);
  if (peer.tags.length > 0) {
    return allowTags.some((tag) => peer.tags.includes(tag));
  }
  if (allowLogins.length > 0 || allowTags.length > 0) {
    const login = users.get(peer.userId) ?? "";
    return Boolean(login && allowLogins.includes(login));
  }
  return self.userId > 0 && peer.userId === self.userId;
}

export function matchTailscaleNode(
  status: TailscaleStatus,
  query: string,
): TailscalePeerNode | undefined {
  const key = normalizeDnsName(query);
  const ipCandidate = isTailscaleIp(query) ? normalizeIp(query) : "";
  return status.peers.find(
    (node) =>
      node.shortName === key ||
      node.hostName.trim().toLowerCase() === key ||
      node.dnsName === key ||
      (ipCandidate !== "" && node.ips.includes(ipCandidate)),
  );
}

export function createTailscaleServerAuthenticator(
  options: TailscaleServerAuthOptions = {},
): AcpServerAuthenticator {
  return {
    mode: "tailscale",
    challengeRequiresAuth: true,
    validateHostname(hostname: string): void {
      const normalized = normalizeIp(hostname);
      check(
        isTailscaleIp(normalized) ||
          (options.allowLoopbackForTest === true && normalized === "127.0.0.1"),
        "Tailscale ACP must bind a Tailscale WireGuard address",
      );
    },
    async authorize(_request: Request, remote: AcpRemoteAddress | null): Promise<boolean> {
      if (!remote) return false;
      if (options.verify) {
        return options.verify(remote.address, remote.port);
      }
      const status = await tailscaleStatus(
        options.socketPath ? { socketPath: options.socketPath } : {},
      );
      const caller = await tailscaleWhoIs(remote.address, remote.port, {
        ...(options.socketPath ? { socketPath: options.socketPath } : {}),
        ...(options.allowLoopbackForTest ? { allowLoopbackForTest: true } : {}),
      });
      return authorizeTailscaleCaller(status.self, caller, options.policy);
    },
    challengeHeaders(): Record<string, string> {
      return { "x-kite-acp-auth": "tailscale" };
    },
  };
}

export function createTailscaleClientAuthenticator(
  options: TailscaleClientAuthOptions = {},
): AcpClientAuthenticator {
  return {
    mode: "tailscale",
    validateEndpoint(endpoint: URL): void {
      const normalized = normalizeIp(endpoint.hostname);
      check(
        isTailscaleIp(normalized) ||
          (options.allowLoopbackForTest === true && normalized === "127.0.0.1"),
        "Tailscale ACP endpoint must target a Tailscale WireGuard address",
      );
    },
    verifyChallenge(response: Response): void {
      check(
        response.status === 204 && response.headers.get("x-kite-acp-auth") === "tailscale",
        "ACP handshake failed: Tailscale identity rejected or endpoint unavailable",
      );
    },
  };
}

function optionalStringList(value: unknown): string[] | undefined {
  if (value === undefined) return undefined;
  return array(value).map(string);
}

function readTailscalePeerFields(peer: MeshPeer): {
  allowLogins?: string[];
  allowTags?: string[];
  socketPath?: string;
  allowLoopbackForTest?: boolean;
} {
  const opts = peer.options;
  const allowLogins =
    "allowLogins" in peer
      ? optionalStringList(peer.allowLogins)
      : opts && opts.allowLogins !== undefined
        ? optionalStringList(opts.allowLogins)
        : undefined;
  const allowTags =
    "allowTags" in peer
      ? optionalStringList(peer.allowTags)
      : opts && opts.allowTags !== undefined
        ? optionalStringList(opts.allowTags)
        : undefined;
  const socketPath =
    "socketPath" in peer && typeof peer.socketPath === "string" && peer.socketPath
      ? peer.socketPath
      : opts
        ? optionalString(opts.socketPath) || undefined
        : undefined;
  const allowLoopbackForTest =
    ("allowLoopbackForTest" in peer && peer.allowLoopbackForTest === true) ||
    (opts?.allowLoopbackForTest === true ? true : undefined);
  return {
    ...(allowLogins ? { allowLogins } : {}),
    ...(allowTags ? { allowTags } : {}),
    ...(socketPath ? { socketPath } : {}),
    ...(allowLoopbackForTest ? { allowLoopbackForTest } : {}),
  };
}

function nodeIdentities(node: TailscalePeerNode): string[] {
  return [node.shortName, node.dnsName, ...node.ips].filter(Boolean);
}

export const tailscaleAuthProvider: MeshAuthProvider = {
  id: "tailscale",

  async resolveServerAuthenticator(
    options: ServerAuthResolveOptions,
  ): Promise<ResolvedServerAuth | undefined> {
    if (options.bestEffort && process.env.KITE_TAILSCALE_DISCOVER === "0") {
      return undefined;
    }
    const socketPath = options.tailscaleSocket || process.env.KITE_TAILSCALE_SOCKET || undefined;
    let initialStatus: TailscaleStatus;
    try {
      initialStatus = await tailscaleStatus(socketPath ? { socketPath } : {});
    } catch (error) {
      if (options.bestEffort) return undefined;
      throw error;
    }
    const bindIp = initialStatus.self.preferredIp;
    if (!bindIp || !isTailscaleIp(bindIp)) {
      if (options.bestEffort) return undefined;
      throw new Error("Tailscale WireGuard IP unavailable on this host");
    }
    const policy: TailscalePolicy = {
      ...(options.allowLogins ? { allowLogins: options.allowLogins } : {}),
      ...(options.allowTags ? { allowTags: options.allowTags } : {}),
    };
    return {
      hostname: bindIp,
      defaultPort: defaultTailscalePort(),
      authenticator: createTailscaleServerAuthenticator({
        ...(socketPath ? { socketPath } : {}),
        policy,
      }),
    };
  },

  parsePeerConfig(name: string, row: ObjectValue, context: AuthContext): TailscalePeer {
    const host = optionalString(row.host).trim() || name;
    const url = optionalString(row.url).trim() || undefined;
    const port =
      row.port === undefined
        ? defaultTailscalePort()
        : acpLimit(row.port, defaultTailscalePort(), 65535);
    check(port >= 1 && port <= 65535, "invalid Tailscale ACP peer port");
    check(/^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,252}$/.test(host), "invalid Tailscale ACP peer host");
    const allowLogins =
      row.allowLogins === undefined ? undefined : array(row.allowLogins).map(string);
    const allowTags = row.allowTags === undefined ? undefined : array(row.allowTags).map(string);
    const socketPath = optionalString(row.socketPath).trim() || context.tailscaleSocket;
    const identities = [normalizeDnsName(host)];
    if (url) {
      try {
        identities.push(normalizeIp(new URL(url).hostname));
      } catch {
        // URL format is validated when connecting.
      }
    }
    return {
      auth: "tailscale",
      host,
      port,
      identities,
      ...(url ? { url } : {}),
      ...(allowLogins ? { allowLogins } : {}),
      ...(allowTags ? { allowTags } : {}),
      ...(socketPath ? { socketPath } : {}),
    };
  },

  async resolveImplicitPeer(
    name: string,
    context: AuthContext,
    signal?: AbortSignal,
  ): Promise<TailscalePeer | undefined> {
    const status = await tailscaleStatus({
      ...(context.tailscaleSocket ? { socketPath: context.tailscaleSocket } : {}),
      ...(signal ? { signal } : {}),
    }).catch(() => undefined);
    if (!status) return undefined;
    const node = matchTailscaleNode(status, name);
    if (!node || !authorizeTailscalePeerNode(status.self, node, status.users)) return undefined;
    return {
      auth: "tailscale",
      host: node.preferredIp ?? name,
      port: defaultTailscalePort(),
      identities: nodeIdentities(node),
      ...(context.tailscaleSocket ? { socketPath: context.tailscaleSocket } : {}),
    };
  },

  async discoverPeers(context: AuthContext, signal?: AbortSignal): Promise<DiscoveredPeer[]> {
    const status = await tailscaleStatus({
      ...(context.tailscaleSocket ? { socketPath: context.tailscaleSocket } : {}),
      ...(signal ? { signal } : {}),
    });
    return status.peers
      .filter(
        (node) =>
          isHostPeerOs(node.os) &&
          authorizeTailscalePeerNode(status.self, node, status.users) &&
          node.shortName.length > 0 &&
          /^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$/.test(node.shortName) &&
          Boolean(node.preferredIp),
      )
      .sort((a, b) => a.shortName.localeCompare(b.shortName))
      .map((node) => {
        const identities = nodeIdentities(node);
        return {
          name: node.shortName,
          identities,
          peer: {
            auth: "tailscale",
            host: node.preferredIp ?? node.shortName,
            port: defaultTailscalePort(),
            identities,
            ...(context.tailscaleSocket ? { socketPath: context.tailscaleSocket } : {}),
          },
        };
      });
  },

  async connectPeer(
    peer: MeshPeer,
    receive: (message: RpcMessage) => void,
    signal?: AbortSignal,
  ): Promise<AcpClient> {
    signal?.throwIfAborted();
    check(peer.auth === "tailscale", "expected Tailscale ACP peer");
    const fields = readTailscalePeerFields(peer);
    const policy: TailscalePolicy = {
      ...(fields.allowLogins ? { allowLogins: fields.allowLogins } : {}),
      ...(fields.allowTags ? { allowTags: fields.allowTags } : {}),
    };
    let endpointUrl = peer.url;
    if (endpointUrl && fields.allowLoopbackForTest === true) {
      return connectAcp(
        endpointUrl,
        createTailscaleClientAuthenticator({ allowLoopbackForTest: true }),
        receive,
        signal,
      );
    }
    const status = await tailscaleStatus({
      ...(fields.socketPath ? { socketPath: fields.socketPath } : {}),
      ...(signal ? { signal } : {}),
    });
    const lookup = endpointUrl ? normalizeIp(new URL(endpointUrl).hostname) : peer.host || "";
    check(lookup, "Tailscale ACP peer host is missing");
    const node = matchTailscaleNode(status, lookup);
    check(
      node?.preferredIp && authorizeTailscalePeerNode(status.self, node, status.users, policy),
      "Tailscale ACP peer is offline or unauthorized in the local tailnet",
    );
    if (!endpointUrl) {
      const port = peer.port ?? defaultTailscalePort();
      endpointUrl = `ws://${formatUrlHost(node.preferredIp)}:${port}/acp`;
    }
    return connectAcp(endpointUrl, createTailscaleClientAuthenticator(), receive, signal);
  },
};
