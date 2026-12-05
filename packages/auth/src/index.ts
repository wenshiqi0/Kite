import { existsSync } from "node:fs";
import {
  check,
  type ObjectValue,
  object,
  optionalString,
  parse,
  type RpcMessage,
} from "@kite/protocol";
import { requireOwnedFile } from "@kite/runtime";
import type { AcpClient } from "@kite/runtime/acp";
import { tailscaleAuthProvider } from "./tailscale";
import { connectTokenPeer, parseTokenPeerConfig } from "./token";
import {
  type AuthContext,
  type DiscoveredPeer,
  isTokenPeer,
  type MeshAuthProvider,
  normalizeDnsName,
  type Peer,
  type PeerCatalog,
} from "./types";

export * from "./tailscale";
export * from "./token";
export * from "./types";

function readPeersFile(file: string): ObjectValue {
  return object(object(parse(requireOwnedFile(file, 65536).toString())).peers);
}

function catalogContext(catalog: PeerCatalog): AuthContext {
  return {
    discover: catalog.discover,
    ...(catalog.tailscaleSocket ? { tailscaleSocket: catalog.tailscaleSocket } : {}),
    ...(catalog.providerOptions ? { providerOptions: catalog.providerOptions } : {}),
  };
}

export class AuthRegistry {
  private readonly providers = new Map<string, MeshAuthProvider>();

  constructor(initial: readonly MeshAuthProvider[] = []) {
    for (const provider of initial) this.register(provider);
  }

  register(provider: MeshAuthProvider): this {
    check(
      /^[a-z][a-z0-9_-]{0,31}$/.test(provider.id) &&
        provider.id !== "token" &&
        provider.id !== "auto",
      `invalid mesh auth provider id: ${provider.id}`,
    );
    this.providers.set(provider.id, provider);
    return this;
  }

  get(id: string): MeshAuthProvider | undefined {
    return this.providers.get(id);
  }

  has(id: string): boolean {
    return this.providers.has(id);
  }

  list(): MeshAuthProvider[] {
    return [...this.providers.values()];
  }

  parsePeerConfig(name: string, row: ObjectValue, context: AuthContext = {}): Peer {
    check(/^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$/.test(name), "invalid ACP peer name");
    const mode = optionalString(row.auth) || "token";
    if (mode === "token") return parseTokenPeerConfig(row);
    const provider = this.providers.get(mode);
    check(provider, "unsupported ACP peer auth mode");
    return provider.parsePeerConfig(name, row, context);
  }

  async resolvePeer(catalog: PeerCatalog, name: string, signal?: AbortSignal): Promise<Peer> {
    check(/^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$/.test(name), "invalid ACP peer name");
    const context = catalogContext(catalog);
    if (catalog.explicitFile || existsSync(catalog.file)) {
      const peers = readPeersFile(catalog.file);
      if (Object.hasOwn(peers, name)) {
        return this.parsePeerConfig(name, object(peers[name]), context);
      }
      if (catalog.explicitFile && !catalog.discover) {
        throw new Error("ACP peer is not configured");
      }
    }
    check(catalog.discover, "ACP peer is not configured");
    for (const provider of this.providers.values()) {
      const resolved = await provider
        .resolveImplicitPeer(name, context, signal)
        .catch(() => undefined);
      if (resolved) return resolved;
    }
    throw new Error("ACP peer is not configured");
  }

  async discoverPeers(
    catalog: PeerCatalog,
    maxPeers: number,
    signal?: AbortSignal,
  ): Promise<{ name: string; target: Peer }[]> {
    const context = catalogContext(catalog);
    const candidates: { name: string; target: Peer }[] = [];
    const seenNames = new Set<string>();
    const seenIdentities = new Set<string>();
    if (catalog.explicitFile || existsSync(catalog.file)) {
      const peers = readPeersFile(catalog.file);
      for (const name of Object.keys(peers).sort()) {
        const target = this.parsePeerConfig(name, object(peers[name]), context);
        candidates.push({ name, target });
        seenNames.add(name);
        if (!isTokenPeer(target)) {
          if (target.host) seenIdentities.add(normalizeDnsName(target.host));
          for (const id of target.identities ?? []) seenIdentities.add(id);
        }
      }
    }
    if (catalog.discover && candidates.length < maxPeers) {
      for (const provider of this.providers.values()) {
        if (candidates.length >= maxPeers) break;
        let discovered: DiscoveredPeer[];
        try {
          discovered = await provider.discoverPeers(context, signal);
        } catch {
          continue;
        }
        for (const entry of discovered) {
          if (candidates.length >= maxPeers) break;
          const ids = entry.identities ?? entry.peer.identities ?? [];
          const covered = seenNames.has(entry.name) || ids.some((id) => seenIdentities.has(id));
          if (covered) continue;
          candidates.push({ name: entry.name, target: entry.peer });
          seenNames.add(entry.name);
          for (const id of ids) seenIdentities.add(id);
        }
      }
    }
    return candidates;
  }

  async connectPeer(
    target: Peer,
    receive: (message: RpcMessage) => void,
    signal?: AbortSignal,
  ): Promise<AcpClient> {
    if (isTokenPeer(target)) {
      return connectTokenPeer(target, receive, signal);
    }
    const provider = this.providers.get(target.auth);
    check(provider, `unsupported ACP peer auth mode: ${target.auth}`);
    return provider.connectPeer(target, receive, signal);
  }
}

export function defaultAuthRegistry(): AuthRegistry {
  return new AuthRegistry([tailscaleAuthProvider]);
}

const sharedDefaultRegistry = defaultAuthRegistry();

export async function connectPeer(
  target: Peer,
  receive: (message: RpcMessage) => void,
  signal?: AbortSignal,
): Promise<AcpClient> {
  return sharedDefaultRegistry.connectPeer(target, receive, signal);
}
