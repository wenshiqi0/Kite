import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { check, type ObjectValue, optionalString, type RpcMessage, string } from "@kite/protocol";
import {
  type AcpClient,
  type AcpClientAuthenticator,
  type AcpServerAuthenticator,
  connectAcp,
  serveAcp,
} from "@kite/runtime/acp";
import {
  AuthRegistry,
  acpToken,
  authorizeTailscaleCaller,
  authorizeTailscalePeerNode,
  createTailscaleClientAuthenticator,
  createTailscaleServerAuthenticator,
  defaultAuthRegistry,
  isHostPeerOs,
  isTailscaleIp,
  type MeshAuthProvider,
  type MeshPeer,
  tailscaleStatus,
  tailscaleWhoIs,
} from "../src/index";

const dirs: string[] = [];
const httpServers: Server[] = [];
const acpServers: ReturnType<typeof serveAcp>[] = [];

afterEach(async () => {
  for (const server of acpServers.splice(0)) server.stop(true);
  await Promise.all(
    httpServers.splice(0).map(
      (server) =>
        new Promise<void>((resolve) => {
          server.close(() => resolve());
        }),
    ),
  );
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

async function mockTailscaled(routes: Record<string, unknown>): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "kite-ts-"));
  dirs.push(dir);
  const sock = join(dir, "tailscaled.sock");
  const server = createServer((req, res) => {
    const parsed = new URL(req.url || "/", "http://local-tailscaled.sock");
    const key = `${parsed.pathname}${parsed.search}`;
    if (!Object.hasOwn(routes, key)) {
      res.writeHead(404);
      res.end();
      return;
    }
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify(routes[key]));
  });
  httpServers.push(server);
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(sock, resolve);
  });
  return sock;
}

test("isTailscaleIp strictly matches 100.64.0.0/10 and fd7a:115c:a1e0::/48", () => {
  expect(isTailscaleIp("100.64.0.1")).toBe(true);
  expect(isTailscaleIp("100.78.81.1")).toBe(true);
  expect(isTailscaleIp("100.127.255.254")).toBe(true);
  expect(isTailscaleIp("::ffff:100.68.73.90")).toBe(true);
  expect(isTailscaleIp("fd7a:115c:a1e0::d031:5102")).toBe(true);
  expect(isTailscaleIp("[fd7a:115c:a1e0:ab12::1]")).toBe(true);

  expect(isTailscaleIp("100.63.255.255")).toBe(false);
  expect(isTailscaleIp("100.128.0.1")).toBe(false);
  expect(isTailscaleIp("fd7a:115c:a1e1::1")).toBe(false);
  expect(isTailscaleIp("127.0.0.1")).toBe(false);
  expect(isTailscaleIp("0.0.0.0")).toBe(false);
  expect(isTailscaleIp("192.168.1.10")).toBe(false);
});

test("LocalAPI parses status/whois and enforces same-user, tag, and self-node rules", async () => {
  const sock = await mockTailscaled({
    "/localapi/v0/status": {
      BackendState: "Running",
      Self: {
        ID: "self-node",
        HostName: "wen-mini",
        DNSName: "wen-mini.taild36e05.ts.net.",
        OS: "linux",
        UserID: 42,
        TailscaleIPs: ["100.78.81.1", "fd7a:115c:a1e0::1"],
        Online: true,
        Tags: null,
      },
      User: {
        "42": { ID: 42, LoginName: "owner@example.com" },
        "99": { ID: 99, LoginName: "guest@example.com" },
      },
      Peer: {
        k1: {
          ID: "peer-t10",
          HostName: "wen-t10",
          DNSName: "wen-t10.taild36e05.ts.net.",
          OS: "linux",
          UserID: 42,
          TailscaleIPs: ["100.68.73.90"],
          Online: true,
          Tags: null,
        },
        k2: {
          ID: "peer-phone",
          HostName: "Pixel",
          DNSName: "pixel.taild36e05.ts.net.",
          OS: "android",
          UserID: 42,
          TailscaleIPs: ["100.82.1.2"],
          Online: true,
          Tags: null,
        },
        k3: {
          ID: "peer-guest",
          HostName: "guest-box",
          DNSName: "guest-box.taild36e05.ts.net.",
          OS: "linux",
          UserID: 99,
          TailscaleIPs: ["100.90.0.5"],
          Online: true,
          Tags: null,
        },
        k4: {
          ID: "peer-tagged",
          HostName: "ci-runner",
          DNSName: "ci-runner.taild36e05.ts.net.",
          OS: "linux",
          UserID: 0,
          TailscaleIPs: ["100.91.0.8"],
          Online: true,
          Tags: ["tag:kite-acp"],
        },
      },
    },
    "/localapi/v0/whois?addr=100.68.73.90%3A51234": {
      Node: {
        ID: 1001,
        Name: "wen-t10.taild36e05.ts.net.",
        ComputedName: "wen-t10",
        User: 42,
        Tags: null,
        Addresses: ["100.68.73.90/32"],
      },
      UserProfile: { ID: 42, LoginName: "owner@example.com" },
    },
    "/localapi/v0/whois?addr=100.78.81.1%3A51235": {
      Node: {
        ID: 1000,
        Name: "wen-mini.taild36e05.ts.net.",
        ComputedName: "wen-mini",
        User: 42,
        Tags: null,
        Addresses: ["100.78.81.1/32"],
      },
      UserProfile: { ID: 42, LoginName: "owner@example.com" },
    },
    "/localapi/v0/whois?addr=100.91.0.8%3A51236": {
      Node: {
        ID: 1002,
        Name: "ci-runner.taild36e05.ts.net.",
        ComputedName: "ci-runner",
        User: 0,
        Tags: ["tag:kite-acp"],
        Addresses: ["100.91.0.8/32"],
      },
      UserProfile: { ID: 0, LoginName: "tagged-devices" },
    },
  });

  const status = await tailscaleStatus({ socketPath: sock });
  expect(status.self.preferredIp).toBe("100.78.81.1");
  expect(status.self.shortName).toBe("wen-mini");

  const hostPeers = status.peers.filter(
    (peer) => isHostPeerOs(peer.os) && authorizeTailscalePeerNode(status.self, peer, status.users),
  );
  expect(hostPeers.map((peer) => peer.shortName)).toEqual(["wen-t10"]);

  const validCaller = await tailscaleWhoIs("::ffff:100.68.73.90", 51234, { socketPath: sock });
  expect(authorizeTailscaleCaller(status.self, validCaller)).toBe(true);

  const selfCaller = await tailscaleWhoIs("100.78.81.1", 51235, { socketPath: sock });
  expect(authorizeTailscaleCaller(status.self, selfCaller)).toBe(false);

  const taggedCaller = await tailscaleWhoIs("100.91.0.8", 51236, { socketPath: sock });
  expect(authorizeTailscaleCaller(status.self, taggedCaller)).toBe(false);
  expect(authorizeTailscaleCaller(status.self, taggedCaller, { allowTags: ["tag:kite-acp"] })).toBe(
    true,
  );

  // Verify defaultAuthRegistry discovers host peers and resolves implicit Tailscale peers.
  const dir = mkdtempSync(join(tmpdir(), "kite-auth-catalog-"));
  dirs.push(dir);
  const registry = defaultAuthRegistry();
  expect(registry.has("tailscale")).toBe(true);
  const catalog = {
    file: join(dir, "peers.json"),
    explicitFile: false,
    tailscaleSocket: sock,
    discover: true,
  };
  const discovered = await registry.discoverPeers(catalog, 16);
  expect(discovered.map((entry) => entry.name)).toEqual(["wen-t10"]);
  const resolved = await registry.resolvePeer(catalog, "wen-t10");
  expect(resolved).toMatchObject({ auth: "tailscale", host: "100.68.73.90" });
});

test("Tailscale ACP mode enforces bind boundary, origin checks, WhoIs verification, and RPC transport", async () => {
  expect(() =>
    serveAcp({
      hostname: "0.0.0.0",
      port: 0,
      auth: createTailscaleServerAuthenticator({ verify: async () => true }),
      connect: () => ({ async receive() {}, close() {} }),
    }),
  ).toThrow("Tailscale WireGuard address");

  let allowCaller = false;
  let connected = 0;
  const server = serveAcp({
    hostname: "127.0.0.1",
    port: 0,
    auth: createTailscaleServerAuthenticator({
      allowLoopbackForTest: true,
      verify: async () => allowCaller,
    }),
    connect(send) {
      connected++;
      return {
        async receive(message) {
          if (message.id !== undefined) send({ id: message.id, result: { ok: true } });
        },
        close() {},
      };
    },
  });
  acpServers.push(server);
  const url = `ws://127.0.0.1:${server.port}/acp`;

  await expect(
    connectAcp(url, createTailscaleClientAuthenticator({ allowLoopbackForTest: true }), () => {}),
  ).rejects.toThrow("Tailscale identity rejected");
  expect(connected).toBe(0);

  allowCaller = true;
  expect(
    (
      await fetch(url.replace("ws:", "http:"), {
        headers: { Origin: "https://evil.example" },
      })
    ).status,
  ).toBe(403);
  expect(connected).toBe(0);

  const replies: RpcMessage[] = [];
  const done = Promise.withResolvers<void>();
  const client = await connectAcp(
    url,
    createTailscaleClientAuthenticator({ allowLoopbackForTest: true }),
    (message) => {
      replies.push(message);
      done.resolve();
    },
  );
  try {
    client.send({ id: 7, method: "initialize", params: {} });
    await done.promise;
    expect(replies).toEqual([{ jsonrpc: "2.0", id: 7, result: { ok: true } }]);
  } finally {
    client.close();
  }
});

test("AuthRegistry supports pluggable custom MeshAuthProvider for discovery, resolution, and ACP transport", async () => {
  let allowMockIdentity = false;
  const expectedIdentity = "node-alpha@mockmesh";

  const mockServerAuthenticator = (): AcpServerAuthenticator => ({
    mode: "mockmesh",
    challengeRequiresAuth: true,
    validateHostname(hostname: string) {
      check(hostname === "127.0.0.1", "mockmesh binds loopback in tests");
    },
    authorize(request: Request) {
      return allowMockIdentity && request.headers.get("x-mockmesh-id") === expectedIdentity;
    },
    challengeHeaders() {
      return { "x-kite-acp-auth": "mockmesh" };
    },
  });

  const mockClientAuthenticator = (identity: string): AcpClientAuthenticator => ({
    mode: "mockmesh",
    validateEndpoint(endpoint: URL) {
      check(endpoint.hostname === "127.0.0.1", "mockmesh targets loopback in tests");
    },
    probeHeaders() {
      return { "x-mockmesh-id": identity };
    },
    verifyChallenge(response: Response) {
      check(
        response.status === 204 && response.headers.get("x-kite-acp-auth") === "mockmesh",
        "ACP handshake failed: mockmesh identity rejected",
      );
    },
    headers() {
      return { "x-mockmesh-id": identity };
    },
  });

  const server = serveAcp({
    hostname: "127.0.0.1",
    port: 0,
    auth: mockServerAuthenticator(),
    connect(send) {
      return {
        async receive(message) {
          if (message.id !== undefined) {
            send({
              id: message.id,
              result: { provider: "mockmesh", method: message.method || "" },
            });
          }
        },
        close() {},
      };
    },
  });
  acpServers.push(server);
  const endpointUrl = `ws://127.0.0.1:${server.port}/acp`;

  const mockMeshProvider: MeshAuthProvider = {
    id: "mockmesh",
    async resolveServerAuthenticator() {
      return {
        hostname: "127.0.0.1",
        defaultPort: 0,
        authenticator: mockServerAuthenticator(),
      };
    },
    parsePeerConfig(name: string, row: ObjectValue): MeshPeer {
      const identity = optionalString(row.identity) || expectedIdentity;
      const url = string(row.url);
      return {
        auth: "mockmesh",
        host: optionalString(row.host) || name,
        url,
        identities: [name, `${name}.mockmesh.local`],
        options: { identity },
      };
    },
    async resolveImplicitPeer(name: string): Promise<MeshPeer | undefined> {
      if (name !== "alpha") return undefined;
      return {
        auth: "mockmesh",
        host: "127.0.0.1",
        url: endpointUrl,
        identities: ["alpha", "alpha.mockmesh.local"],
        options: { identity: expectedIdentity },
      };
    },
    async discoverPeers() {
      return [
        {
          name: "alpha",
          identities: ["alpha", "alpha.mockmesh.local"],
          peer: {
            auth: "mockmesh",
            host: "127.0.0.1",
            url: endpointUrl,
            identities: ["alpha", "alpha.mockmesh.local"],
            options: { identity: expectedIdentity },
          },
        },
        {
          name: "beta",
          identities: ["beta", "beta.mockmesh.local"],
          peer: {
            auth: "mockmesh",
            host: "127.0.0.1",
            url: endpointUrl,
            identities: ["beta", "beta.mockmesh.local"],
            options: { identity: expectedIdentity },
          },
        },
      ];
    },
    async connectPeer(
      peer: MeshPeer,
      receive: (message: RpcMessage) => void,
      signal?: AbortSignal,
    ): Promise<AcpClient> {
      check(peer.url, "mockmesh peer requires url");
      const identity = optionalString(peer.options?.identity) || expectedIdentity;
      return connectAcp(peer.url, mockClientAuthenticator(identity), receive, signal);
    },
  };

  // Register ONLY mockmesh (no Tailscale!) into a fresh AuthRegistry.
  const registry = new AuthRegistry().register(mockMeshProvider);
  expect(registry.has("mockmesh")).toBe(true);
  expect(registry.has("tailscale")).toBe(false);

  const dir = mkdtempSync(join(tmpdir(), "kite-mockmesh-"));
  dirs.push(dir);
  const tokenFile = join(dir, "token");
  acpToken(tokenFile, true);
  const peersFile = join(dir, "peers.json");
  writeFileSync(
    peersFile,
    JSON.stringify({
      peers: {
        configured: {
          auth: "mockmesh",
          host: "beta.mockmesh.local",
          url: endpointUrl,
          identity: expectedIdentity,
        },
      },
    }),
    { mode: 0o600 },
  );

  // Explicit catalog with discovery enabled merges configured + discovered and deduplicates beta.
  const catalog = { file: peersFile, explicitFile: true, discover: true };
  const discovered = await registry.discoverPeers(catalog, 16);
  expect(discovered.map((entry) => entry.name)).toEqual(["configured", "alpha"]);

  // Implicit peer resolution via mockmesh without touching peers.json entry.
  const implicitAlpha = await registry.resolvePeer(catalog, "alpha");
  expect(implicitAlpha).toMatchObject({ auth: "mockmesh", url: endpointUrl });

  // Rejected when identity is not authorized.
  await expect(registry.connectPeer(implicitAlpha, () => {})).rejects.toThrow(
    "mockmesh identity rejected",
  );

  // Authorized connection exchanges JSON-RPC messages cleanly.
  allowMockIdentity = true;
  const replies: RpcMessage[] = [];
  const done = Promise.withResolvers<void>();
  const client = await registry.connectPeer(implicitAlpha, (message) => {
    replies.push(message);
    done.resolve();
  });
  try {
    client.send({ id: 99, method: "initialize", params: {} });
    await done.promise;
    expect(replies).toEqual([
      { jsonrpc: "2.0", id: 99, result: { provider: "mockmesh", method: "initialize" } },
    ]);
  } finally {
    client.close();
  }
});
