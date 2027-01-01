import { afterEach, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { array, type ObjectValue, object, optionalString, parse } from "@kite/protocol";
import { ACP_MESSAGE_LIMIT, ACP_PLACEMENT_METHOD } from "@kite/protocol/acp";
import { reconcileStandaloneDelegationOnHumanTurn, registryKey } from "@kite/providers/catalog";
import {
  observeCodexHumanTurn,
  observeCodexProxyLine,
  type Registry,
  readCodexTurnApprovalPolicy,
  registerCodexListener,
  registryPath,
} from "@kite/providers/codex";
import { antigravityMcpServers, codexConfigOverrides } from "@kite/providers/kite-context";
import { lines, startTicks, tryLock } from "@kite/runtime";
import { serveAcp } from "@kite/runtime/acp";
import { acpTask, acpToken, probeNativeExecHarness } from "../src/acp";

const nodes: Server[] = [];
const directories: string[] = [],
  servers: ReturnType<typeof serveAcp>[] = [];
afterEach(() => {
  for (const node of nodes.splice(0)) node.close();
  for (const server of servers.splice(0)) server.stop(true);
  for (const dir of directories.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function fixture(hold = false, placement?: { score: number | null; refuseSpawn?: boolean }) {
  const root = mkdtempSync(join(tmpdir(), "kite-acp-client-"));
  directories.push(root);
  const tokenFile = join(root, "token"),
    token = acpToken(tokenFile, true),
    calls: string[] = [],
    created: ObjectValue[] = [],
    permissions: boolean[] = [];
  const server = serveAcp({
    port: 0,
    token,
    connect(send) {
      let promptId: string | number | null | undefined;
      return {
        async receive(message) {
          if (message.method) {
            calls.push(message.method);
            if (message.method === "session/cancel") {
              if (promptId !== undefined)
                send({ id: promptId, result: { stopReason: "cancelled" } });
              return;
            }
            const p = object(message.params ?? {});
            if (message.method === "session/new") created.push(p);
            if (message.method === ACP_PLACEMENT_METHOD && message.id !== undefined) {
              send({ id: message.id, result: { score: placement?.score ?? null } });
              return;
            }
            if (
              message.method === "session/new" &&
              placement?.refuseSpawn &&
              message.id !== undefined
            ) {
              send({ id: message.id, error: { code: -32000, message: "workspace is occupied" } });
              return;
            }
            if (message.method === "session/prompt") {
              send({
                method: "session/update",
                params: {
                  sessionId: "remote-session",
                  update: {
                    sessionUpdate: "tool_call",
                    toolCallId: "compile",
                    status: "in_progress",
                    content: [],
                  },
                },
              });
              send({
                id: "permission",
                method: "session/request_permission",
                params: {
                  sessionId: "remote-session",
                  toolCall: { rawInput: { command: "bun run typecheck", cwd: root } },
                  options: [
                    { optionId: "allow", kind: "allow_once" },
                    { optionId: "deny", kind: "reject_once" },
                  ],
                },
              });
              promptId = message.id;
              return;
            }
            if (message.id !== undefined)
              send({
                id: message.id,
                result:
                  message.method === "initialize"
                    ? {
                        protocolVersion: 1,
                        _meta: {
                          kite: {
                            controlPlaneVersion: 2,
                            controlMethods: placement ? [ACP_PLACEMENT_METHOD] : [],
                          },
                        },
                      }
                    : message.method === "session/prompt"
                      ? { stopReason: "end_turn" }
                      : { sessionId: optionalString(p.sessionId) || "remote-session" },
              });
          } else if (message.id === "permission") {
            permissions.push(object(object(message.result).outcome).optionId === "allow");
            send({
              method: "session/update",
              params: {
                sessionId: "remote-session",
                update: {
                  sessionUpdate: "agent_message_chunk",
                  content: { type: "text", text: "Mini typecheck completed" },
                },
              },
            });
            if (promptId !== undefined && !hold)
              send({ id: promptId, result: { stopReason: "end_turn" } });
          }
        },
        close() {},
      };
    },
  });
  servers.push(server);
  const peer = { url: `ws://127.0.0.1:${server.port}/acp`, tokenFile };
  const peers = join(root, "peers.json");
  writeFileSync(peers, JSON.stringify({ peers: { mini: peer } }), { mode: 0o600 });
  return { root, peer, peers, calls, created, permissions };
}

function callerFixture(root: string) {
  const codexThread = "cb495004-826c-4603-b99a-b2fe50ecd267";
  const managedThread = "cced3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const codex = { machine: "caller-host", sessionId: "a".repeat(32), provider: "codex" };
  const managed = { machine: codex.machine, sessionId: "b".repeat(32), provider: "antigravity" };
  const managedRoot = { ...managed, sessionId: "d".repeat(32) };
  const isolated = { ...managed, sessionId: "e".repeat(32) };
  const catalog = join(root, ".local/share/kite");
  mkdirSync(catalog, { recursive: true });
  writeFileSync(
    join(catalog, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 1,
      sessions: [
        {
          id: codex.sessionId,
          title: "Owned Codex fixture",
          provider: codex.provider,
          reference: {
            source: "kite:codex",
            agent: codex.provider,
            kind: "id",
            value: codexThread,
          },
        },
        {
          id: managed.sessionId,
          title: "Owned managed fixture",
          provider: managed.provider,
          delegation: { parent: codex, policy: "strict" },
          reference: {
            source: "kite:harness",
            agent: managed.provider,
            kind: "id",
            value: managedThread,
          },
        },
        {
          id: managedRoot.sessionId,
          title: "Owned managed root fixture",
          provider: managedRoot.provider,
          reference: {
            source: "kite:harness",
            agent: managedRoot.provider,
            kind: "id",
            value: "2e8986cc-49b6-4e4b-8dc0-3de6211e6f12",
          },
        },
        {
          id: isolated.sessionId,
          title: "Owned isolated fixture",
          provider: isolated.provider,
          delegation: { parent: codex, policy: "isolated_auto", worktreeIsolated: true },
          reference: {
            source: "kite:harness",
            agent: isolated.provider,
            kind: "id",
            value: "a43595f8-b167-4af4-9343-f23da08705f0",
          },
        },
      ],
    }),
    { mode: 0o600 },
  );
  const env: NodeJS.ProcessEnv = { ...process.env, HOME: root, KITE_ACP_MACHINE: codex.machine };
  delete env.CODEX_THREAD_ID;
  delete env.KITE_SESSION_ID;
  delete env.KITE_CODEX_MCP_SOCKET;
  delete env.KITE_ACP_NODE_SOCKET;
  return { env, codexThread, codex, managed, managedRoot, isolated };
}

async function turnFixture(root: string, env: NodeJS.ProcessEnv) {
  const path = join(root, ".local/share/kite/sessions.json");
  const catalog = object(parse(readFileSync(path, "utf8")));
  const bindings = new Map<string, string>();
  for (const row of array(catalog.sessions).map(object)) {
    const thread = String(object(row.reference).value);
    row.pane_id = row.provider === "codex" ? "hc:t10" : `kite-harness-${thread}`;
    bindings.set(String(row.pane_id), thread);
  }
  writeFileSync(path, JSON.stringify(catalog), { mode: 0o600 });
  const state: { current: unknown; reads: number } = { current: null, reads: 0 };
  const socketPath = join(root, "turn.sock");
  const node = createServer((socket) => {
    socket.once("data", (buffer) => {
      const request = object(parse(buffer.toString()));
      const [pane, thread] = array(request.args);
      const ok = request.method === "standalone-params" && bindings.get(String(pane)) === thread;
      state.reads++;
      socket.end(`${JSON.stringify({ ok, result: state.current })}\n`);
    });
  });
  nodes.push(node);
  await new Promise<void>((resolve, reject) => {
    node.once("error", reject);
    node.listen(socketPath, resolve);
  });
  chmodSync(socketPath, 0o600);
  env.KITE_ACP_NODE_SOCKET = socketPath;
  return state;
}

test("standalone turn parameters apply before placement, without overriding children or caller authorization", async () => {
  const f = fixture(false, { score: 1 });
  const caller = callerFixture(f.root);
  const turn = await turnFixture(f.root, caller.env);
  const spawn = async (id: string | undefined, ...args: string[]) => {
    const child = Bun.spawn(
      [
        process.execPath,
        resolve("packages/host/src/cli.ts"),
        "acp",
        "spawn",
        "--peers",
        f.peers,
        "--cwd",
        f.root,
        ...args,
      ],
      {
        env: { ...caller.env, ...(id && { KITE_SESSION_ID: id }) },
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
      },
    );
    const [code, error] = await Promise.all([child.exited, new Response(child.stderr).text()]);
    if (code !== 0) throw new Error(error);
    return object(object(f.created.at(-1)?._meta).kite);
  };
  const automatic = caller.isolated.sessionId;
  const manual = caller.managedRoot.sessionId;
  const strict = caller.managed.sessionId;
  const defaults = {
    provider: "codex",
    model: "custom",
    effort: "medium",
    policy: "human_in_the_loop",
  };
  turn.current = defaults;
  const standalone = await spawn(automatic, "--standalone");
  expect(standalone).toMatchObject({
    provider: "codex",
    model: "custom",
    effort: "medium",
    delegation: { policy: "human_in_the_loop", spawnedBy: caller.isolated },
  });
  expect(standalone.delegation).not.toHaveProperty("inheritedFromParent");
  expect(await spawn(automatic)).toMatchObject({
    provider: "antigravity",
    delegation: { parent: caller.isolated, policy: "auto", inheritedFromParent: true },
  });
  expect(await spawn(undefined, "--standalone")).toMatchObject({
    provider: "antigravity",
    delegation: { policy: "strict" },
  });
  expect(turn.reads).toBe(1);
  expect(await spawn(strict, "--standalone")).toMatchObject({ delegation: { policy: "strict" } });
  const other = await spawn(manual, "--standalone", "--provider", "pi");
  expect(other.provider).toBe("pi");
  expect(other.model).toBeUndefined();
  expect(other.effort).toBeUndefined();
  const override = await spawn(automatic, "--standalone", "--model", "other", "--policy", "strict");
  expect(override).toMatchObject({
    provider: "codex",
    model: "other",
    delegation: { policy: "strict" },
  });
  expect(override.effort).toBeUndefined();
  expect(await spawn(manual, "--standalone", "--effort", "low")).toMatchObject({
    model: "custom",
    effort: "low",
  });
  for (const invalid of [
    { provider: "unknown" },
    { model: "alone" },
    { policy: "unknown" },
    { turbo: true },
    { provider: "codex", model: "x".repeat(257) },
    { provider: "pi", effort: "\n" },
  ]) {
    turn.current = invalid;
    await expect(spawn(automatic, "--standalone")).rejects.toThrow();
  }
  turn.current = defaults;
  expect(await spawn(automatic, "--standalone")).toMatchObject({
    model: "custom",
    delegation: { policy: "human_in_the_loop" },
  });
  turn.current = { policy: "auto" };
  expect(await spawn(automatic, "--standalone")).toMatchObject({
    delegation: { policy: "auto", inheritedFromParent: true },
  });
  const before = f.created.length;
  await expect(spawn(manual, "--standalone")).rejects.toThrow("Turbo");
  await expect(spawn(strict, "--standalone", "--worktree-isolated")).rejects.toThrow("Strict");
  expect(f.created.length).toBe(before);
  expect(await spawn(manual, "--standalone", "--worktree-isolated")).toMatchObject({
    delegation: { policy: "isolated_auto" },
  });
  expect(await spawn(manual, "--standalone", "--policy", "human_in_the_loop")).toMatchObject({
    delegation: { policy: "human_in_the_loop" },
  });
  turn.current = null;
  expect(await spawn(manual, "--standalone")).toMatchObject({
    provider: "antigravity",
    delegation: { policy: "human_in_the_loop" },
  });
});

test("ACP spawn binds the verified caller and requires explicit standalone intent", async () => {
  const f = fixture();
  const caller = callerFixture(f.root);
  const spawn = async (extra: NodeJS.ProcessEnv, ...args: string[]) => {
    const child = Bun.spawn(
      [
        process.execPath,
        resolve("packages/host/src/cli.ts"),
        "acp",
        "spawn",
        "--peers",
        f.peers,
        "--peer",
        "mini",
        "--cwd",
        f.root,
        "--provider",
        "codex",
        ...args,
      ],
      { env: { ...caller.env, ...extra }, stdin: "ignore", stdout: "ignore", stderr: "pipe" },
    );
    const [code, error] = await Promise.all([child.exited, new Response(child.stderr).text()]);
    return { code, error };
  };
  const latest = () => object(object(object(f.created.at(-1)?._meta).kite).delegation);
  const codex = { CODEX_THREAD_ID: caller.codexThread };
  expect(await spawn(codex)).toMatchObject({ code: 0 });
  expect(latest().parent).toEqual(caller.codex);
  expect(latest().policy).toBe("human_in_the_loop");
  const conflicting = { ...codex, KITE_SESSION_ID: caller.managed.sessionId };
  expect((await spawn(conflicting)).error).toContain("Could not verify the active Kite parent");
  expect((await spawn(conflicting, "--standalone")).error).toContain(
    "Could not verify the active Kite parent",
  );
  expect(f.created).toHaveLength(1);
  expect(await spawn({ KITE_SESSION_ID: caller.managed.sessionId })).toMatchObject({ code: 0 });
  expect(latest().parent).toEqual(caller.managed);
  expect(latest().policy).toBe("strict");
  expect(await spawn({ KITE_SESSION_ID: caller.managedRoot.sessionId })).toMatchObject({ code: 0 });
  expect(latest().parent).toEqual(caller.managedRoot);
  expect(latest().policy).toBe("human_in_the_loop");
  expect(await spawn({ KITE_SESSION_ID: caller.isolated.sessionId })).toMatchObject({ code: 0 });
  expect(latest().parent).toEqual(caller.isolated);
  // A verified automatic parent subtask inherits `auto` with explicit provenance.
  expect(latest().policy).toBe("auto");
  expect(latest().inheritedFromParent).toBe(true);
  expect(await spawn(codex, "--policy", "strict")).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(
    (
      await spawn(
        codex,
        "--parent-machine",
        "wrong-host",
        "--parent-session",
        caller.codex.sessionId,
      )
    ).error,
  ).toContain("Explicit parent does not match");
  expect((await spawn({ ...codex, KITE_SESSION_ID: "c".repeat(32) })).error).toContain(
    "Could not verify the active Kite parent",
  );
  expect((await spawn({})).error).toContain("Kite caller context unavailable");
  expect(
    (
      await spawn(
        {},
        "--standalone",
        "--parent-machine",
        "external-host",
        "--parent-session",
        "external-context",
      )
    ).error,
  ).toContain("standalone and parent are mutually exclusive");
  expect(f.created).toHaveLength(5);
  expect(await spawn({}, "--standalone")).toMatchObject({ code: 0 });
  expect(latest().parent).toBeUndefined();
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(
    await spawn({}, "--parent-machine", "external-host", "--parent-session", "external-context"),
  ).toMatchObject({ code: 0 });
  expect(latest().parent).toEqual({ machine: "external-host", sessionId: "external-context" });
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();
});

test("ACP parent permission inheritance propagates Turbo/Full-Auto and blocks strict escalation", async () => {
  const f = fixture();
  const codexThread = "11495004-826c-4603-b99a-b2fe50ecd267";
  const agyTurboThread = "22ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const agyNativeThread = "33ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const agyDefaultThread = "44ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const plyBypassThread = "55ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const autoParentThread = "66ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const strictParentThread = "77ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const piTurboThread = "88ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const piNativeThread = "99ed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const piDefaultThread = "aaed3f7b-e252-4bb4-b641-3f57f8a7ccd2";
  const machine = "parent-host";
  const ids = {
    codex: "1".repeat(32),
    agyTurbo: "2".repeat(32),
    agyNative: "3".repeat(32),
    agyDefault: "4".repeat(32),
    plyBypass: "5".repeat(32),
    autoParent: "6".repeat(32),
    strictParent: "7".repeat(32),
    piTurbo: "8".repeat(32),
    piNative: "9".repeat(32),
    piDefault: "a".repeat(32),
  };
  const shareDir = join(f.root, ".local/share/kite");
  const harnessDir = (thread: string) => join(f.root, ".local/state/kite/harnesses", thread);
  mkdirSync(shareDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 1,
      sessions: [
        {
          id: ids.codex,
          title: "Codex Parent",
          provider: "codex",
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: codexThread },
        },
        {
          id: ids.agyTurbo,
          title: "Antigravity Turbo Parent",
          provider: "antigravity",
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: agyTurboThread,
          },
        },
        {
          id: ids.agyNative,
          title: "Antigravity Native Turbo Parent",
          provider: "antigravity",
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: agyNativeThread,
          },
        },
        {
          id: ids.agyDefault,
          title: "Antigravity Default Parent",
          provider: "antigravity",
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: agyDefaultThread,
          },
        },
        {
          id: ids.plyBypass,
          title: "Ply Bypass Parent",
          provider: "ply",
          reference: { source: "kite:harness", agent: "ply", kind: "id", value: plyBypassThread },
        },
        {
          id: ids.autoParent,
          title: "Auto Subtask Parent",
          provider: "antigravity",
          delegation: {
            parent: { machine, sessionId: ids.agyTurbo, provider: "antigravity" },
            policy: "auto",
            inheritedFromParent: true,
          },
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: autoParentThread,
          },
        },
        {
          id: ids.strictParent,
          title: "Strict Subtask Parent",
          provider: "antigravity",
          delegation: {
            parent: { machine, sessionId: ids.codex, provider: "codex" },
            policy: "strict",
          },
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: strictParentThread,
          },
        },
        {
          id: ids.piTurbo,
          title: "Pi Turbo Parent",
          provider: "pi",
          reference: {
            source: "kite:harness",
            agent: "pi",
            kind: "id",
            value: piTurboThread,
          },
        },
        {
          id: ids.piNative,
          title: "Pi Native Turbo Parent",
          provider: "pi",
          reference: {
            source: "kite:harness",
            agent: "pi",
            kind: "id",
            value: piNativeThread,
          },
        },
        {
          id: ids.piDefault,
          title: "Pi Default Parent",
          provider: "pi",
          reference: {
            source: "kite:harness",
            agent: "pi",
            kind: "id",
            value: piDefaultThread,
          },
        },
      ],
    }),
    { mode: 0o600 },
  );

  // Authoritative state.json / native.json fixtures for managed harness parents.
  mkdirSync(harnessDir(agyTurboThread), { recursive: true });
  writeFileSync(
    join(harnessDir(agyTurboThread), "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 1,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      session_settings: { tool_permission: "turbo" },
    }),
  );
  mkdirSync(harnessDir(agyNativeThread), { recursive: true });
  writeFileSync(
    join(harnessDir(agyNativeThread), "native.json"),
    JSON.stringify({
      sessionId: "native-1",
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    }),
  );
  mkdirSync(harnessDir(agyDefaultThread), { recursive: true });
  // Active state.json says default even if older native.json had turbo.
  writeFileSync(
    join(harnessDir(agyDefaultThread), "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 2,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      session_settings: { tool_permission: "default" },
    }),
  );
  writeFileSync(
    join(harnessDir(agyDefaultThread), "native.json"),
    JSON.stringify({
      sessionId: "native-2",
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    }),
  );
  mkdirSync(harnessDir(plyBypassThread), { recursive: true });
  writeFileSync(
    join(harnessDir(plyBypassThread), "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 1,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      session_settings: { approval_mode: "bypass" },
    }),
  );
  mkdirSync(harnessDir(piTurboThread), { recursive: true });
  writeFileSync(
    join(harnessDir(piTurboThread), "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 1,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      session_settings: { tool_permission: "turbo" },
    }),
  );
  mkdirSync(harnessDir(piNativeThread), { recursive: true });
  writeFileSync(
    join(harnessDir(piNativeThread), "native.json"),
    JSON.stringify({
      sessionId: "pi-native-1",
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    }),
  );
  mkdirSync(harnessDir(piDefaultThread), { recursive: true });
  writeFileSync(
    join(harnessDir(piDefaultThread), "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 2,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      session_settings: { tool_permission: "default" },
    }),
  );
  writeFileSync(
    join(harnessDir(piDefaultThread), "native.json"),
    JSON.stringify({
      sessionId: "pi-native-2",
      hasHistory: true,
      restorable: true,
      toolPermission: "turbo",
    }),
  );

  const baseEnv: NodeJS.ProcessEnv = { ...process.env, HOME: f.root, KITE_ACP_MACHINE: machine };
  delete baseEnv.CODEX_THREAD_ID;
  delete baseEnv.KITE_SESSION_ID;
  delete baseEnv.CODEX_HOME;

  const spawn = async (extra: NodeJS.ProcessEnv, ...args: string[]) => {
    const child = Bun.spawn(
      [
        process.execPath,
        resolve("packages/host/src/cli.ts"),
        "acp",
        "spawn",
        "--peers",
        f.peers,
        "--peer",
        "mini",
        "--cwd",
        f.root,
        "--provider",
        "codex",
        ...args,
      ],
      { env: { ...baseEnv, ...extra }, stdin: "ignore", stdout: "ignore", stderr: "pipe" },
    );
    const [code, error] = await Promise.all([child.exited, new Response(child.stderr).text()]);
    return { code, error };
  };
  const latest = () => object(object(object(f.created.at(-1)?._meta).kite).delegation);

  // 1. Antigravity Turbo parent -> child defaults to auto + inheritedFromParent: true.
  expect(await spawn({ KITE_SESSION_ID: ids.agyTurbo })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 2. Antigravity native.json Turbo fallback -> child defaults to auto + inheritedFromParent: true.
  expect(await spawn({ KITE_SESSION_ID: ids.agyNative })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 3. Antigravity Default parent stays human_in_the_loop and CANNOT escalate to auto.
  expect(await spawn({ KITE_SESSION_ID: ids.agyDefault })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  const defaultEsc = await spawn({ KITE_SESSION_ID: ids.agyDefault }, "--policy", "auto");
  expect(defaultEsc.code).not.toBe(0);
  expect(defaultEsc.error).toContain("requires a verified local parent");

  // 4. Ply Bypass parent -> child defaults to auto + inheritedFromParent: true.
  expect(await spawn({ KITE_SESSION_ID: ids.plyBypass })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 4b. Pi Turbo / native.json Turbo / Default parent permission inheritance matches Antigravity.
  expect(await spawn({ KITE_SESSION_ID: ids.piTurbo })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });
  expect(await spawn({ KITE_SESSION_ID: ids.piNative })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });
  expect(await spawn({ KITE_SESSION_ID: ids.piDefault })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  const piDefaultEsc = await spawn({ KITE_SESSION_ID: ids.piDefault }, "--policy", "auto");
  expect(piDefaultEsc.code).not.toBe(0);
  expect(piDefaultEsc.error).toContain("requires a verified local parent");

  // 5. Explicit stricter override on Turbo parent honors stricter policy without inheritance.
  expect(
    await spawn({ KITE_SESSION_ID: ids.agyTurbo }, "--policy", "human_in_the_loop"),
  ).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(await spawn({ KITE_SESSION_ID: ids.agyTurbo }, "--policy", "strict")).toMatchObject({
    code: 0,
  });
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();

  // 6. Grandchild inheritance from an `auto` parent subtask.
  expect(await spawn({ KITE_SESSION_ID: ids.autoParent })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 7. Strict parent defaults to strict and REFUSES escalation to auto or isolated_auto.
  expect(await spawn({ KITE_SESSION_ID: ids.strictParent })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect((await spawn({ KITE_SESSION_ID: ids.strictParent }, "--policy", "auto")).error).toContain(
    "Strict parent session cannot escalate",
  );
  expect(
    (await spawn({ KITE_SESSION_ID: ids.strictParent }, "--policy", "isolated_auto")).error,
  ).toContain("Strict parent session cannot escalate");

  // 8. Codex parent with host config.toml `approval_policy = "never"` -> auto + inheritedFromParent.
  const codexHome = join(f.root, ".codex");
  mkdirSync(codexHome, { recursive: true });
  writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "never"\n');
  expect(await spawn({ CODEX_THREAD_ID: codexThread })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 9. Codex per-turn Kite UI override (`on-request`) revokes auto even if config.toml says `never`.
  const permDir = join(f.root, ".local/state/kite/codex/permissions");
  mkdirSync(permDir, { recursive: true });
  writeFileSync(
    join(permDir, `${codexThread}.json`),
    JSON.stringify({
      protocol: 1,
      pane: "codex:direct",
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      thread_id: codexThread,
      approval_policy: "on-request",
      updated_ms: Date.now(),
    }),
  );
  expect(await spawn({ CODEX_THREAD_ID: codexThread })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  const codexDefaultEsc = await spawn({ CODEX_THREAD_ID: codexThread }, "--policy", "auto");
  expect(codexDefaultEsc.code).not.toBe(0);
  expect(codexDefaultEsc.error).toContain("requires a verified local parent");

  // 10. Codex per-turn Kite UI override (`never`) grants auto even when config.toml says `on-request`.
  writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "on-request"\n');
  writeFileSync(
    join(permDir, `${codexThread}.json`),
    JSON.stringify({
      protocol: 1,
      pane: "codex:direct",
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      thread_id: codexThread,
      approval_policy: "never",
      updated_ms: Date.now(),
    }),
  );
  expect(await spawn({ CODEX_THREAD_ID: codexThread })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // 11. External standalone & external parent callers CANNOT escalate to `auto` and NEVER set inheritedFromParent.
  const standaloneEsc = await spawn({}, "--standalone", "--policy", "auto");
  expect(standaloneEsc.code).not.toBe(0);
  expect(standaloneEsc.error).toContain("requires a verified local parent");
  const externalEsc = await spawn(
    {},
    "--parent-machine",
    "external-host",
    "--parent-session",
    "ext-1",
    "--policy",
    "auto",
  );
  expect(externalEsc.code).not.toBe(0);
  expect(externalEsc.error).toContain("requires a verified local parent");

  // 12. Verified local Kite sessions calling `--standalone` keep top-level topology (no `parent`),
  // record `spawnedBy` provenance, and retain their verified permission tier without escalating.
  expect(await spawn({ KITE_SESSION_ID: ids.agyTurbo }, "--standalone")).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({
    policy: "auto",
    inheritedFromParent: true,
    spawnedBy: { machine, sessionId: ids.agyTurbo, provider: "antigravity" },
  });
  expect(latest().parent).toBeUndefined();

  expect(
    await spawn({ KITE_SESSION_ID: ids.agyTurbo }, "--standalone", "--policy", "human_in_the_loop"),
  ).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({
    policy: "human_in_the_loop",
    spawnedBy: { machine, sessionId: ids.agyTurbo, provider: "antigravity" },
  });
  expect(latest().parent).toBeUndefined();
  expect(latest().inheritedFromParent).toBeUndefined();

  expect(await spawn({ KITE_SESSION_ID: ids.agyDefault }, "--standalone")).toMatchObject({
    code: 0,
  });
  expect(latest()).toMatchObject({
    policy: "human_in_the_loop",
    spawnedBy: { machine, sessionId: ids.agyDefault, provider: "antigravity" },
  });
  expect(latest().parent).toBeUndefined();
  expect(latest().inheritedFromParent).toBeUndefined();
  const manualStandaloneEsc = await spawn(
    { KITE_SESSION_ID: ids.agyDefault },
    "--standalone",
    "--policy",
    "auto",
  );
  expect(manualStandaloneEsc.code).not.toBe(0);
  expect(manualStandaloneEsc.error).toContain("requires a verified local parent");

  expect(await spawn({ KITE_SESSION_ID: ids.strictParent }, "--standalone")).toMatchObject({
    code: 0,
  });
  expect(latest()).toMatchObject({
    policy: "strict",
    spawnedBy: { machine, sessionId: ids.strictParent, provider: "antigravity" },
  });
  expect(latest().parent).toBeUndefined();
  expect(
    (await spawn({ KITE_SESSION_ID: ids.strictParent }, "--standalone", "--policy", "auto")).error,
  ).toContain("Strict parent session cannot escalate");
  expect(
    (
      await spawn(
        { KITE_SESSION_ID: ids.strictParent },
        "--standalone",
        "--policy",
        "isolated_auto",
      )
    ).error,
  ).toContain("Strict parent session cannot escalate");

  expect(await spawn({ CODEX_THREAD_ID: codexThread }, "--standalone")).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({
    policy: "auto",
    inheritedFromParent: true,
    spawnedBy: { machine, sessionId: ids.codex, provider: "codex" },
  });
  expect(latest().parent).toBeUndefined();

  // Invalid caller session ID with --standalone must still fail closed.
  expect((await spawn({ KITE_SESSION_ID: "f".repeat(32) }, "--standalone")).error).toContain(
    "Could not verify the active Kite parent",
  );

  // 13. Explicit --turbo fails closed instead of silently downgrading to manual approval.
  expect(await spawn({ KITE_SESSION_ID: ids.agyTurbo }, "--standalone", "--turbo")).toMatchObject({
    code: 0,
  });
  expect(latest()).toMatchObject({
    policy: "auto",
    inheritedFromParent: true,
  });

  const nonTurboFail = await spawn({ KITE_SESSION_ID: ids.agyDefault }, "--standalone", "--turbo");
  expect(nonTurboFail.code).not.toBe(0);
  expect(nonTurboFail.error).toContain("Explicit Turbo requested");

  expect(
    await spawn(
      { KITE_SESSION_ID: ids.agyDefault },
      "--standalone",
      "--turbo",
      "--worktree-isolated",
    ),
  ).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({
    policy: "isolated_auto",
    worktreeIsolated: true,
  });

  const strictTurboFail = await spawn(
    { KITE_SESSION_ID: ids.strictParent },
    "--standalone",
    "--turbo",
  );
  expect(strictTurboFail.code).not.toBe(0);
  expect(strictTurboFail.error).toContain("Strict parent session cannot escalate");

  const conflictTurboFail = await spawn(
    { KITE_SESSION_ID: ids.agyTurbo },
    "--standalone",
    "--turbo",
    "--policy",
    "human_in_the_loop",
  );
  expect(conflictTurboFail.code).not.toBe(0);
  expect(conflictTurboFail.error).toContain("conflicts with non-automatic policy");

  const missingWorktreeFail = await spawn(
    { KITE_SESSION_ID: ids.agyDefault },
    "--standalone",
    "--policy",
    "isolated_auto",
  );
  expect(missingWorktreeFail.code).not.toBe(0);
  expect(missingWorktreeFail.error).toContain("requires worktreeIsolated: true");
});

test("Human UI takeover reconciles standalone delegation policy without unlocking delegated children", async () => {
  const f = fixture();
  const machine = "human-host";
  const standaloneStrictId = "1".repeat(32);
  const standaloneAutoId = "2".repeat(32);
  const childStrictId = "3".repeat(32);
  const codexStandaloneId = "4".repeat(32);
  const standaloneStrictThread = "11111111-2222-3333-4444-555555555555";
  const standaloneAutoThread = "22222222-2222-3333-4444-555555555555";
  const childStrictThread = "33333333-2222-3333-4444-555555555555";
  const codexStandaloneThread = "44444444-2222-3333-4444-555555555555";
  const shareDir = join(f.root, ".local/share/kite");
  const harnessDir = (thread: string) => join(f.root, ".local/state/kite/harnesses", thread);
  mkdirSync(shareDir, { recursive: true, mode: 0o700 });
  for (const [thread, permission] of [
    [standaloneStrictThread, "turbo"],
    [standaloneAutoThread, "default"],
    [childStrictThread, "turbo"],
  ] as const) {
    mkdirSync(harnessDir(thread), { recursive: true, mode: 0o700 });
    writeFileSync(
      join(harnessDir(thread), "state.json"),
      JSON.stringify({ session_settings: { tool_permission: permission } }),
      { mode: 0o600 },
    );
  }
  const codexHome = join(f.root, ".codex");
  mkdirSync(codexHome, { recursive: true, mode: 0o700 });
  writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "on-request"\n', {
    mode: 0o600,
  });
  const codexPermDir = join(f.root, ".local/state/kite/codex/permissions");
  mkdirSync(codexPermDir, { recursive: true, mode: 0o700 });
  const pane = `codex:${codexStandaloneThread}`;
  const writeCodexPerm = (approvalPolicy: string) =>
    writeFileSync(
      join(codexPermDir, `${codexStandaloneThread}.json`),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        thread_id: codexStandaloneThread,
        approval_policy: approvalPolicy,
        updated_ms: Date.now(),
      }),
      { mode: 0o600 },
    );
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 1,
      sessions: [
        {
          id: standaloneStrictId,
          provider: "antigravity",
          title: "Standalone strict",
          cwd: f.root,
          archived: false,
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: standaloneStrictThread,
          },
          delegation: { policy: "strict" },
        },
        {
          id: standaloneAutoId,
          provider: "antigravity",
          title: "Standalone auto",
          cwd: f.root,
          archived: false,
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: standaloneAutoThread,
          },
          delegation: {
            policy: "auto",
            inheritedFromParent: true,
            spawnedBy: { machine, sessionId: "9".repeat(32), provider: "codex" },
          },
        },
        {
          id: childStrictId,
          provider: "antigravity",
          title: "Child strict",
          cwd: f.root,
          archived: false,
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: childStrictThread,
          },
          delegation: {
            parent: { machine, sessionId: "8".repeat(32), provider: "codex" },
            policy: "strict",
          },
        },
        {
          id: codexStandaloneId,
          provider: "codex",
          title: "Codex standalone strict",
          cwd: f.root,
          pane_id: pane,
          archived: false,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: codexStandaloneThread,
          },
          delegation: { policy: "strict" },
        },
      ],
    }),
    { mode: 0o600 },
  );

  const env: NodeJS.ProcessEnv = { ...process.env, HOME: f.root, KITE_ACP_MACHINE: machine };
  delete env.CODEX_THREAD_ID;
  delete env.KITE_SESSION_ID;
  const spawn = async (extra: NodeJS.ProcessEnv, ...args: string[]) => {
    const child = Bun.spawn(
      [
        process.execPath,
        resolve("packages/host/src/cli.ts"),
        "acp",
        "spawn",
        "--peers",
        f.peers,
        "--peer",
        "mini",
        "--cwd",
        f.root,
        "--provider",
        "codex",
        ...args,
      ],
      { env: { ...env, ...extra }, stdin: "ignore", stdout: "ignore", stderr: "pipe" },
    );
    const [code, error] = await Promise.all([child.exited, new Response(child.stderr).text()]);
    return { code, error };
  };
  const latest = () => object(object(object(f.created.at(-1)?._meta).kite).delegation);

  // Before human takeover, standalone strict stays strict and standalone auto stays auto.
  expect(await spawn({ KITE_SESSION_ID: standaloneStrictId })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("strict");

  const prevHome = process.env.HOME;
  const prevCodexHome = process.env.CODEX_HOME;
  process.env.HOME = f.root;
  process.env.CODEX_HOME = codexHome;
  try {
    // Human sends a UI turn with Turbo on the standalone strict session -> unlocks strict.
    expect(await reconcileStandaloneDelegationOnHumanTurn({ id: standaloneStrictId }, false)).toBe(
      true,
    );
    // Human downgrades the standalone auto session to default -> clears auto & inheritedFromParent.
    expect(await reconcileStandaloneDelegationOnHumanTurn({ id: standaloneAutoId }, true)).toBe(
      true,
    );
    // Delegated child strict session is never unlocked by standalone reconciliation.
    expect(await reconcileStandaloneDelegationOnHumanTurn({ id: childStrictId }, false)).toBe(
      false,
    );
    // Human sends a Codex UI turn with approvalPolicy="never" -> unlocks standalone strict.
    writeCodexPerm("never");
    expect(
      await reconcileStandaloneDelegationOnHumanTurn(
        { codexThreadId: codexStandaloneThread },
        false,
      ),
    ).toBe(true);
  } finally {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
  }

  // Standalone strict session after human Turbo turn can now inherit `auto`.
  expect(await spawn({ KITE_SESSION_ID: standaloneStrictId })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // Standalone auto session after human downgrade to default now stays human_in_the_loop and blocks auto.
  expect(await spawn({ KITE_SESSION_ID: standaloneAutoId })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect((await spawn({ KITE_SESSION_ID: standaloneAutoId }, "--policy", "auto")).error).toContain(
    "requires a verified local parent",
  );

  // Delegated strict child stays strict.
  expect(await spawn({ KITE_SESSION_ID: childStrictId })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("strict");

  // Codex standalone strict session after human UI turn with approvalPolicy="never" can now inherit `auto`.
  expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
  expect(latest()).toMatchObject({ policy: "auto", inheritedFromParent: true });

  // Codex human downgrade back to on-request revokes auto.
  writeCodexPerm("on-request");
  const prevHome2 = process.env.HOME;
  const prevCodexHome2 = process.env.CODEX_HOME;
  process.env.HOME = f.root;
  process.env.CODEX_HOME = codexHome;
  try {
    expect(
      await reconcileStandaloneDelegationOnHumanTurn(
        { codexThreadId: codexStandaloneThread },
        true,
      ),
    ).toBe(false); // already human_in_the_loop
  } finally {
    if (prevHome2 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome2;
    if (prevCodexHome2 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome2;
  }
  expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();

  // Defense-in-depth (B-2): even if sessions.json still holds stale `policy: "auto"`,
  // explicit live manual state (`tool_permission: "default"` or Codex `"on-request"`)
  // MUST revoke auto inheritance and block `--policy auto`.
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 99,
      sessions: [
        {
          id: standaloneAutoId,
          provider: "antigravity",
          title: "Stale auto harness",
          cwd: f.root,
          archived: false,
          reference: {
            source: "kite:harness",
            agent: "antigravity",
            kind: "id",
            value: standaloneAutoThread,
          },
          delegation: {
            policy: "auto",
            inheritedFromParent: true,
            spawnedBy: { machine, sessionId: "9".repeat(32), provider: "codex" },
          },
        },
        {
          id: codexStandaloneId,
          provider: "codex",
          title: "Stale auto Codex",
          cwd: f.root,
          pane_id: pane,
          archived: false,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: codexStandaloneThread,
          },
          delegation: {
            policy: "auto",
            inheritedFromParent: true,
            spawnedBy: { machine, sessionId: "9".repeat(32), provider: "antigravity" },
          },
        },
      ],
    }),
  );
  // standaloneAutoThread has state.json tool_permission="default"; codexStandaloneThread has on-request override.
  expect(await spawn({ KITE_SESSION_ID: standaloneAutoId })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect((await spawn({ KITE_SESSION_ID: standaloneAutoId }, "--policy", "auto")).error).toContain(
    "requires a verified local parent",
  );
  expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(
    (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
  ).toContain("requires a verified local parent");

  // Round 2 B-2 regression: if catalog lock times out while upgrading a human_in_the_loop
  // standalone Codex session from on-request -> never, per-turn permission MUST stay on-request
  // and subsequent spawn MUST NOT inherit auto.
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 100,
      sessions: [
        {
          id: codexStandaloneId,
          provider: "codex",
          title: "Standalone HITL Codex",
          cwd: f.root,
          pane_id: pane,
          archived: false,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: codexStandaloneThread,
          },
          delegation: { policy: "human_in_the_loop" },
        },
      ],
    }),
  );
  writeCodexPerm("on-request");
  const prevHome3 = process.env.HOME;
  const prevCodexHome3 = process.env.CODEX_HOME;
  process.env.HOME = f.root;
  process.env.CODEX_HOME = codexHome;
  const holdCatalogLock = tryLock(join(shareDir, "sessions.lock"));
  expect(holdCatalogLock).toBeDefined();
  try {
    await expect(
      reconcileStandaloneDelegationOnHumanTurn({ codexThreadId: codexStandaloneThread }, false, 60),
    ).rejects.toThrow("lock timed out");
    expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBe("on-request");
  } finally {
    holdCatalogLock?.();
    if (prevHome3 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome3;
    if (prevCodexHome3 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome3;
  }
  expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("human_in_the_loop");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(
    (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
  ).toContain("requires a verified local parent");

  // Round 3 B-2 reverse-failure regression: on a standalone `strict` Codex session with
  // config.toml `approval_policy = "never"`, if persisting `permissions/` fails (EEXIST),
  // `observeCodexHumanTurn` MUST fail closed without unlocking `strict`, so subsequent spawn
  // stays `strict` and cannot inherit `auto` from config.toml.
  writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "never"\n');
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 101,
      sessions: [
        {
          id: codexStandaloneId,
          provider: "codex",
          title: "Standalone strict Codex reverse fail",
          cwd: f.root,
          pane_id: pane,
          archived: false,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: codexStandaloneThread,
          },
          delegation: { policy: "strict" },
        },
      ],
    }),
    { mode: 0o600 },
  );
  rmSync(codexPermDir, { recursive: true, force: true });
  writeFileSync(codexPermDir, "blocking-file");
  const prevHome4 = process.env.HOME;
  const prevCodexHome4 = process.env.CODEX_HOME;
  process.env.HOME = f.root;
  process.env.CODEX_HOME = codexHome;
  try {
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: codexStandaloneThread, approvalPolicy: "on-request" },
        }),
      ),
    ).rejects.toThrow();
  } finally {
    rmSync(codexPermDir, { force: true });
    if (prevHome4 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome4;
    if (prevCodexHome4 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome4;
  }
  expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
  expect(latest().policy).toBe("strict");
  expect(latest().inheritedFromParent).toBeUndefined();
  expect(
    (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
  ).toContain("Strict parent session cannot escalate");

  // Round 4 B-2 post-rename dir-fsync failure regression:
  // (1) Standalone `human_in_the_loop` session with existing `on-request` perm file: if a `never`
  //     turn renames the permission file and then parent dir fsync fails, rollback MUST restore
  //     `on-request` so subsequent spawn stays `human_in_the_loop` and rejects `--policy auto`.
  writeFileSync(
    join(shareDir, "sessions.json"),
    JSON.stringify({
      version: 1,
      revision: 102,
      sessions: [
        {
          id: codexStandaloneId,
          provider: "codex",
          title: "Standalone HITL Codex post-rename fsync fail",
          cwd: f.root,
          pane_id: pane,
          archived: false,
          reference: {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: codexStandaloneThread,
          },
          delegation: { policy: "human_in_the_loop" },
        },
      ],
    }),
  );
  mkdirSync(codexPermDir, { recursive: true, mode: 0o700 });
  const ownerSock = join(f.root, "codex-r4.sock");
  const ownerServer = Bun.serve({
    unix: ownerSock,
    fetch() {
      return new Response("ok");
    },
  });
  chmodSync(ownerSock, 0o600);
  const ownerProc = Bun.spawn(
    [process.execPath, "-e", "setInterval(() => {}, 1000)", "app-server", `unix://${ownerSock}`],
    { stdout: "ignore", stderr: "ignore" },
  );
  const ownerTicks = startTicks(ownerProc.pid);
  expect(ownerTicks).toBeTruthy();
  const prevHome5 = process.env.HOME;
  const prevCodexHome5 = process.env.CODEX_HOME;
  process.env.HOME = f.root;
  process.env.CODEX_HOME = codexHome;
  let sawNeverBeforeRollback = false;
  try {
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ownerTicks,
        socket: ownerSock,
        last_open_ms: Date.now(),
      }),
      { mode: 0o600 },
    );
    writeFileSync(
      join(codexPermDir, `${codexStandaloneThread}.json`),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ownerTicks,
        thread_id: codexStandaloneThread,
        approval_policy: "on-request",
        updated_ms: Date.now(),
      }),
      { mode: 0o600 },
    );
    const permFilePath = join(codexPermDir, `${codexStandaloneThread}.json`);
    // The UI resolves "Use current host setting" to the host's on-request
    // before sending. Verify the next launch uses that concrete policy.
    for (const approvalPolicy of ["never", "on-request"]) {
      await observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: codexStandaloneThread, approvalPolicy },
        }),
      );
      expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBe(approvalPolicy);
      expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
      expect(latest().policy).toBe(approvalPolicy === "never" ? "auto" : "human_in_the_loop");
    }
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: codexStandaloneThread, approvalPolicy: "never" },
        }),
        {
          syncDir: (dirPath) => {
            if (dirPath === codexPermDir) {
              const raw = JSON.parse(readFileSync(permFilePath, "utf8")) as {
                approval_policy?: string;
              };
              sawNeverBeforeRollback = raw.approval_policy === "never";
              throw new Error("simulated permissions dir fsync failure");
            }
          },
        },
      ),
    ).rejects.toThrow("simulated permissions dir fsync failure");
    expect(sawNeverBeforeRollback).toBe(true);
    expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBe("on-request");
    if (prevHome5 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome5;
    if (prevCodexHome5 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome5;
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
    ).toContain("requires a verified local parent");

    // Round 5 B-2 concurrent-delete CAS regression end-to-end:
    // Host config is manual (`on-request`), session starts with stale `never` per-turn override.
    // UI submits `on-request`, a concurrent update deletes the override before `syncDir` throws ->
    // rollback MUST NOT resurrect stale `never`, so subsequent spawn stays `human_in_the_loop`
    // and rejects `--policy auto`.
    writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "on-request"\n');
    writeFileSync(
      permFilePath,
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ownerTicks,
        thread_id: codexStandaloneThread,
        approval_policy: "never",
        updated_ms: Date.now(),
      }),
    );
    process.env.HOME = f.root;
    process.env.CODEX_HOME = codexHome;
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: codexStandaloneThread, approvalPolicy: "on-request" },
        }),
        {
          syncDir: (dirPath) => {
            if (dirPath === codexPermDir) {
              rmSync(permFilePath, { force: true });
              throw new Error("simulated concurrent delete before sync error");
            }
          },
        },
      ),
    ).rejects.toThrow("simulated concurrent delete before sync error");
    expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBeUndefined();
    if (prevHome5 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome5;
    if (prevCodexHome5 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome5;
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
    ).toContain("requires a verified local parent");

    // Round 6 B-3 end-to-end regression: standalone `auto` Codex session downgraded by UI to
    // `human_in_the_loop` + `on-request` -> stale ACP `observeCodexProxyLine(..., "never")` MUST
    // reject without overwriting `on-request`, and subsequent ordinary child AND standalone spawns
    // MUST stay `human_in_the_loop` and reject `--policy auto`.
    writeFileSync(
      join(shareDir, "sessions.json"),
      JSON.stringify({
        version: 1,
        revision: 103,
        sessions: [
          {
            id: codexStandaloneId,
            provider: "codex",
            title: "Standalone auto Codex B-3 race",
            cwd: f.root,
            pane_id: pane,
            archived: false,
            reference: {
              source: "kite:codex",
              agent: "codex",
              kind: "id",
              value: codexStandaloneThread,
            },
            delegation: {
              policy: "auto",
              inheritedFromParent: true,
              spawnedBy: { machine, sessionId: "9".repeat(32), provider: "antigravity" },
            },
          },
        ],
      }),
    );
    process.env.HOME = f.root;
    process.env.CODEX_HOME = codexHome;
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: codexStandaloneThread, approvalPolicy: "on-request" },
      }),
    );
    expect(() =>
      observeCodexProxyLine(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: codexStandaloneThread, approvalPolicy: "never" },
        }),
      ),
    ).toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');
    expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBe("on-request");
    if (prevHome5 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome5;
    if (prevCodexHome5 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome5;
    // Ordinary child spawn cannot inherit revoked auto.
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
    ).toContain("requires a verified local parent");
    // Standalone spawn also cannot inherit revoked auto.
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--standalone")).toMatchObject({
      code: 0,
    });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--standalone", "--policy", "auto"))
        .error,
    ).toContain("requires a verified local parent");

    // PR #97 B-1 regression: with global Codex config.toml `approval_policy = "never"`,
    // after human UI downgrades standalone `auto` -> `human_in_the_loop` + `on-request`,
    // a subsequent ordinary non-auto ACP turn (passing `approvalPolicy: "on-request"`) MUST
    // preserve the manual override so NEITHER ordinary child NOR standalone spawn re-inherits `auto`.
    writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "never"\n', { mode: 0o600 });
    process.env.HOME = f.root;
    process.env.CODEX_HOME = codexHome;
    observeCodexProxyLine(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: codexStandaloneThread, approvalPolicy: "on-request", input: [] },
      }),
    );
    expect(readCodexTurnApprovalPolicy(pane, codexStandaloneThread)).toBe("on-request");
    if (prevHome5 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome5;
    if (prevCodexHome5 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome5;
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread })).toMatchObject({ code: 0 });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--policy", "auto")).error,
    ).toContain("requires a verified local parent");
    expect(await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--standalone")).toMatchObject({
      code: 0,
    });
    expect(latest().policy).toBe("human_in_the_loop");
    expect(latest().inheritedFromParent).toBeUndefined();
    expect(
      (await spawn({ CODEX_THREAD_ID: codexStandaloneThread }, "--standalone", "--policy", "auto"))
        .error,
    ).toContain("requires a verified local parent");
  } finally {
    if (prevHome5 === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome5;
    if (prevCodexHome5 === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome5;
    ownerServer.stop(true);
    ownerProc.kill("SIGTERM");
    await ownerProc.exited;
  }
});

test("ACP defaults to the least loaded eligible peer for a nested child and honors an explicit peer", async () => {
  const busy = fixture(false, { score: 990 }),
    idle = fixture(false, { score: 350 }),
    unmeasured = fixture(false, { score: null }),
    older = fixture();
  const caller = callerFixture(busy.root);
  writeFileSync(
    busy.peers,
    JSON.stringify({
      peers: { busy: busy.peer, idle: idle.peer, unmeasured: unmeasured.peer, older: older.peer },
    }),
  );
  async function spawn(...target: string[]) {
    const child = Bun.spawn(
      [
        process.execPath,
        resolve("packages/host/src/cli.ts"),
        "acp",
        "spawn",
        "--peers",
        busy.peers,
        "--cwd",
        busy.root,
        "--provider",
        "codex",
        ...target,
      ],
      {
        env: { ...caller.env, KITE_SESSION_ID: caller.managed.sessionId },
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      },
    );
    const [code, stdout, stderr] = await Promise.all([
      child.exited,
      new Response(child.stdout).text(),
      new Response(child.stderr).text(),
    ]);
    expect(stderr).toBe("");
    expect(code).toBe(0);
    return object(parse(stdout));
  }
  expect((await spawn()).peer).toBe("idle");
  expect(busy.created).toHaveLength(0);
  expect(unmeasured.created).toHaveLength(0);
  expect(older.created).toHaveLength(0);
  const delegated = object(object(idle.created[0]?._meta).kite);
  expect(object(delegated.delegation).parent).toEqual(caller.managed);
  expect((await spawn("--peer", "busy")).peer).toBe("busy");
  expect(busy.created).toHaveLength(1);
  expect(idle.created).toHaveLength(1);
  expect(busy.calls.filter((call) => call === ACP_PLACEMENT_METHOD)).toHaveLength(1);
});

test("a failed spawn on the recommended peer is never retried on another peer", async () => {
  const preferred = fixture(false, { score: 1, refuseSpawn: true }),
    alternate = fixture(false, { score: 2 });
  writeFileSync(
    preferred.peers,
    JSON.stringify({ peers: { preferred: preferred.peer, alternate: alternate.peer } }),
  );
  const invocation =
    await Bun.$`${process.execPath} packages/host/src/cli.ts acp spawn --peers ${preferred.peers} --cwd ${preferred.root} --provider codex --standalone`
      .quiet()
      .nothrow();
  expect(invocation.exitCode).not.toBe(0);
  expect(invocation.stderr.toString()).toContain("ACP spawn on preferred: workspace is occupied");
  expect(preferred.created).toHaveLength(1);
  expect(alternate.created).toHaveLength(0);
});
test("task client returns remote progress and defaults to rejecting unapproved commands", async () => {
  const f = fixture();
  const result = object(await acpTask({ peer: f.peer, cwd: f.root, prompt: "typecheck" }));
  expect(result.sessionId).toBe("remote-session");
  expect(result.text).toBe("Mini typecheck completed");
  expect(f.permissions).toEqual([false]);
  expect(f.calls).toEqual(["initialize", "session/new", "session/prompt"]);
});
test("exact command authorization applies once to the explicitly named workspace", async () => {
  const f = fixture();
  await acpTask({
    peer: f.peer,
    cwd: f.root,
    prompt: "typecheck",
    allowCommands: ["bun run typecheck"],
  });
  expect(f.permissions).toEqual([true]);
});
test("the shipped CLI reads prompts from stdin and emits one structured result", async () => {
  const f = fixture();
  const child = Bun.spawn(
    [
      process.execPath,
      resolve("packages/host/src/cli.ts"),
      "acp",
      "task",
      "--peers",
      f.peers,
      "--peer",
      "mini",
      "--cwd",
      f.root,
    ],
    {
      stdin: Buffer.from("typecheck the shared source"),
      stdout: "pipe",
      stderr: "pipe",
      env: { ...process.env, KITE_AGENT_RESOURCE_CONTROL: "0" },
    },
  );
  const [stdout, stderr, code] = await Promise.all([
    new Response(child.stdout).text(),
    new Response(child.stderr).text(),
    child.exited,
  ]);
  expect(code).toBe(0);
  expect(JSON.parse(stdout)).toMatchObject({
    sessionId: "remote-session",
    text: "Mini typecheck completed",
  });
  expect(stderr).toContain("session/update");
  expect(stdout).not.toContain(acpToken(f.peer.tokenFile));
});

test.each(["direct", "launcher"])(
  "Codex MCP %s binding",
  async (mode) => {
    const f = fixture();
    const caller = callerFixture(f.root);
    const paramsFixture = await turnFixture(f.root, caller.env);
    const socket = join(f.root, "owner.sock");
    const pane = "hc:t10";
    const path = join(f.root, ".local/share/kite/sessions.json");
    const catalog = object(parse(readFileSync(path, "utf8")));
    const record = object(array(catalog.sessions)[0]);
    record.pane_id = pane;
    record.automatic_title = true;
    const save = () => writeFileSync(path, JSON.stringify(catalog), { mode: 0o600 });
    save();
    const state = join(f.root, ".local/state/kite/codex");
    mkdirSync(join(state, "permissions"), { recursive: true });
    const listing = join(f.root, "loaded.json");
    const load = (...data: string[]) =>
      writeFileSync(listing, JSON.stringify({ data }), { mode: 0o600 });
    load(caller.codexThread);
    const overrides = codexConfigOverrides(
      { KITE_CLI_PATH: process.execPath },
      undefined,
      undefined,
      f.root,
      undefined,
      socket,
    );
    // Exercise the actual stdio transport as the direct child of a fake app-server.
    // Both the WebSocket and the ACP peer live entirely inside this test.
    const app = `
      import { chmodSync, readFileSync } from "node:fs";
      const socket = ${JSON.stringify(socket)};
      const server = Bun.serve({
        unix: socket,
        fetch(req, server) { if (!server.upgrade(req)) return new Response("upgrade required"); },
        websocket: { message(ws, raw) {
          const {id, method} = JSON.parse(raw);
          if (id === undefined) return;
          const result = method === "thread/loaded/list"
            ? JSON.parse(readFileSync(${JSON.stringify(listing)}, "utf8")) : {};
          ws.send(JSON.stringify({id, result}));
        } },
      });
      chmodSync(socket, 0o600);
      const config = Bun.TOML.parse(${JSON.stringify(overrides.filter((s) => s.startsWith("mcp_servers.kite_acp.")).join("\n"))});
      const mcp = Bun.spawn([process.execPath, ${JSON.stringify(resolve("packages/host/src/cli.ts"))},
        "acp", "mcp", "--peers", ${JSON.stringify(f.peers)}], {
        stdin: "inherit", stdout: "inherit", stderr: "inherit",
        env: { ...process.env, ...config.mcp_servers.kite_acp.env },
      });
      await mcp.exited;
      server.stop(true);
    `;
    const listen = ["app-server", "--listen", `unix://${socket}`];
    const launch =
      mode === "direct"
        ? app
        : `
    const server = Bun.spawn([process.execPath, "-e", ${JSON.stringify(app)}, ...${JSON.stringify(listen)}], {
      stdin: "inherit", stdout: "inherit", stderr: "inherit",
    });
    process.exit(await server.exited);
  `;
    const owner = Bun.spawn([process.execPath, "-e", launch, ...listen], {
      env: caller.env,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "inherit",
    });
    const ticks = startTicks(owner.pid);
    if (!ticks) throw new Error("mock owner unavailable");
    const binding: Registry = { protocol: 1, pane, pid: owner.pid, start_ticks: ticks, socket };
    const registry = join(state, `${registryKey(pane)}.json`);
    const saveBinding = (row: Registry) =>
      writeFileSync(registry, JSON.stringify(row), { mode: 0o600 });
    const policy = (approval_policy: string) =>
      writeFileSync(
        join(state, "permissions", `${caller.codexThread}.json`),
        JSON.stringify({ ...binding, thread_id: caller.codexThread, approval_policy }),
        { mode: 0o600 },
      );
    const messages = lines(owner.stdout, ACP_MESSAGE_LIMIT);
    let id = 0;
    const request = async (method: string, params: ObjectValue) => {
      owner.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id: ++id, method, params })}\n`);
      await owner.stdin.flush();
      const reply = object(parse((await messages.next()).value));
      expect(reply.id).toBe(id);
      return object(reply.result);
    };
    const spawn = (extra: ObjectValue = {}) =>
      request("tools/call", {
        name: "kite_session_spawn",
        arguments: { peer: "mini", cwd: f.root, ...extra },
      });
    const latest = () => object(object(object(f.created.at(-1)?._meta).kite).delegation);
    try {
      const initResult = await request("initialize", { protocolVersion: "2024-11-05" });
      expect(optionalString(initResult.instructions)).toContain("kite_session_title");
      const listed = array((await request("tools/list", {})).tools).map(object);
      const listedTitle = listed.find((t) => t.name === "kite_session_title");
      expect(object(listedTitle?.annotations).readOnlyHint).toBe(true);
      registerCodexListener(binding);
      expect(!!binding.app_server).toBe(mode === "launcher");
      expect(binding.pid).toBe(owner.pid);
      saveBinding(binding);
      policy("never");
      const title = (args: ObjectValue) =>
        request("tools/call", { name: "kite_session_title", arguments: args });
      expect(
        (await title({ title: "wrong session", sessionId: caller.managed.sessionId })).isError,
      ).toBe(true);
      expect((await title({ title: "  \n\t " })).isError).toBe(true);
      const longTitle =
        "A very long semantic title suggestion that exceeds forty eight characters cleanly";
      expect((await title({ title: `  "${longTitle}"\n` })).structuredContent).toEqual({
        updated: true,
        title: longTitle.slice(0, 48).trim(),
      });
      expect((await title({ title: "late" })).structuredContent).toEqual({
        updated: false,
        title: "late",
      });
      const saved = array(object(parse(readFileSync(path, "utf8"))).sessions).map(object);
      expect(saved[0]).toMatchObject({
        title: longTitle.slice(0, 48).trim(),
        automatic_title: false,
      });
      expect(saved[1]?.title).toBe("Owned managed fixture");
      expect(f.calls).toEqual([]);
      expect((await spawn({ standalone: true })).isError).toBe(false);
      expect(latest()).toEqual({
        spawnedBy: caller.codex,
        policy: "auto",
        inheritedFromParent: true,
      });
      expect((await spawn()).isError).toBe(false);
      expect(latest()).toEqual({ parent: caller.codex, policy: "auto", inheritedFromParent: true });
      paramsFixture.current = { policy: "human_in_the_loop" };
      expect((await spawn({ standalone: true, turbo: false })).isError).toBe(false);
      expect(latest()).toEqual({ spawnedBy: caller.codex, policy: "human_in_the_loop" });
      paramsFixture.current = null;
      policy("on-request");
      expect((await spawn({ standalone: true })).isError).toBe(false);
      expect(latest()).toEqual({ spawnedBy: caller.codex, policy: "human_in_the_loop" });
      expect((await spawn({ standalone: true, policy: "auto" })).isError).toBe(true);
      policy("never");
      record.delegation = { policy: "strict" };
      save();
      expect((await spawn({ standalone: true })).isError).toBe(false);
      expect(latest()).toEqual({ spawnedBy: caller.codex, policy: "strict" });
      // Invalid managed bindings must never produce anonymous strict sessions.
      load();
      expect((await spawn({ standalone: true })).isError).toBe(true);
      load(caller.codexThread, crypto.randomUUID());
      expect((await spawn({ standalone: true })).isError).toBe(true);
      load(crypto.randomUUID());
      expect((await spawn({ standalone: true })).isError).toBe(true);
      load(caller.codexThread);
      record.archived = true;
      save();
      expect((await spawn({ standalone: true })).isError).toBe(true);
      record.archived = false;
      save();
      expect((await spawn({ parent: caller.managed })).isError).toBe(true);
      if (binding.app_server) {
        saveBinding({ ...binding, app_server: { ...binding.app_server, start_ticks: "stale" } });
        expect((await spawn({ standalone: true })).isError).toBe(true);
        saveBinding({ ...binding, app_server: { ...binding.app_server, pid: owner.pid } });
        expect((await spawn({ standalone: true })).isError).toBe(true);
      }
      saveBinding({ ...binding, start_ticks: "stale" });
      expect((await spawn({ standalone: true })).isError).toBe(true);
      expect(f.created).toHaveLength(5);
    } finally {
      owner.stdin.end();
      await owner.exited;
    }
  },
  10_000,
);

test("MCP processes cancellation while a remote task is in flight", async () => {
  const f = fixture(true),
    child = Bun.spawn(
      [process.execPath, resolve("packages/host/src/cli.ts"), "acp", "mcp", "--peers", f.peers],
      {
        stdin: "pipe",
        stdout: "pipe",
        stderr: "ignore",
        env: { ...process.env, KITE_AGENT_RESOURCE_CONTROL: "0" },
      },
    ),
    reader = child.stdout.getReader();
  let buffer = "";
  const response = async (id: number) => {
    for (;;) {
      const end = buffer.indexOf("\n");
      if (end >= 0) {
        const line = buffer.slice(0, end);
        buffer = buffer.slice(end + 1);
        const value = JSON.parse(line);
        if (value.id === id) return value;
        continue;
      }
      const chunk = await reader.read();
      if (chunk.done) throw new Error("MCP exited");
      buffer += Buffer.from(chunk.value).toString();
    }
  };
  const send = (value: unknown) => {
    child.stdin.write(`${JSON.stringify(value)}\n`);
    void child.stdin.flush();
  };
  try {
    send({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2024-11-05" },
    });
    expect((await response(1)).result.serverInfo.name).toBe("kite-acp");
    send({
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: {
        name: "kite_remote_task",
        arguments: { peer: "mini", cwd: f.root, prompt: "typecheck" },
      },
    });
    for (let n = 0; n < 100 && !f.calls.includes("session/prompt"); n++) await Bun.sleep(5);
    expect(f.calls).toContain("session/prompt");
    send({ jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: 3 } });
    expect((await response(3)).result.structuredContent.result.stopReason).toBe("cancelled");
    expect(f.calls.filter((method) => method === "session/prompt").length).toBe(1);
  } finally {
    child.stdin.end();
    child.kill();
    reader.releaseLock();
    await child.exited;
  }
});

test("MCP keeps status and cancel available during multi-peer waits and closes losing transports", async () => {
  const dir = mkdtempSync(join(tmpdir(), "kite-mcp-v2-"));
  directories.push(dir);
  const tokenFile = join(dir, "token"),
    token = acpToken(tokenFile, true);
  const id = "b".repeat(32);
  const caller = callerFixture(dir);
  const paramsFixture = await turnFixture(dir, caller.env);
  const created: ObjectValue[] = [];
  const answered: ObjectValue[] = [];
  const waits: (() => void)[] = [];
  const listed: ObjectValue[] = [];
  const reads: ObjectValue[] = [];
  let waiting = 0,
    closed = 0;
  const serve = (winner: boolean) => {
    const server = serveAcp({
      port: 0,
      token,
      connect(send) {
        let waitingHere = false;
        return {
          async receive(message) {
            const requestId = message.id;
            if (requestId === undefined) return;
            if (message.method === "initialize")
              send({
                id: requestId,
                result: {
                  protocolVersion: 1,
                  _meta: {
                    kite: {
                      controlPlaneVersion: 2,
                      controlMethods: winner
                        ? [ACP_PLACEMENT_METHOD, "_kite/session/answer", "_kite/session/decide"]
                        : [ACP_PLACEMENT_METHOD],
                    },
                  },
                },
              });
            if (
              message.method === "_kite/session/answer" ||
              message.method === "_kite/session/decide"
            ) {
              answered.push(object(message.params));
              send({ id: requestId, result: { sessionId: id, answered: true } });
            }
            if (message.method === ACP_PLACEMENT_METHOD)
              send({ id: requestId, result: { score: winner ? 20 : 100 } });
            if (message.method === "_kite/session/status" || message.method === "session/cancel")
              send({ id: requestId, result: { sessionId: id, state: "working" } });
            if (message.method === "session/new") {
              created.push(object(message.params));
              send({ id: requestId, result: { sessionId: id } });
            }
            if (message.method === "session/list") {
              listed.push(object(message.params));
              send({ id: requestId, result: { sessions: [] } });
            }
            if (message.method === "_kite/session/read") {
              reads.push(object(message.params));
              send({ id: requestId, result: { sessionId: id, turns: [], truncated: false } });
            }
            if (message.method === "_kite/session/wait_any") {
              waiting++;
              waitingHere = true;
              if (winner)
                waits.push(() =>
                  send({
                    id: requestId,
                    result: {
                      timedOut: false,
                      sessions: [{ sessionId: id, state: "waiting_question" }],
                    },
                  }),
                );
            }
          },
          close() {
            if (waitingHere && !winner) closed++;
          },
        };
      },
    });
    servers.push(server);
    return { url: `ws://127.0.0.1:${server.port}/acp`, tokenFile };
  };
  const peers = join(dir, "peers.json");
  writeFileSync(peers, JSON.stringify({ peers: { a: serve(false), b: serve(true) } }), {
    mode: 0o600,
  });
  const agentMcp = antigravityMcpServers(
    { KITE_SESSION_ID: caller.managed.sessionId, KITE_CLI_PATH: process.execPath },
    { homeDir: dir, readText: () => null },
  ).find((server) => server.name === "kite_acp");
  if (!agentMcp) throw new Error("missing injected Antigravity MCP");
  const child = Bun.spawn(
    [process.execPath, resolve("packages/host/src/cli.ts"), "acp", "mcp", "--peers", peers],
    {
      env: {
        ...caller.env,
        ...Object.fromEntries(agentMcp.env.map(({ name, value }) => [name, value])),
      },
      stdin: "pipe",
      stdout: "pipe",
      stderr: "ignore",
    },
  );
  const responses = new Map<number, unknown>();
  const output = (async () => {
    for await (const line of lines(child.stdout, ACP_MESSAGE_LIMIT)) {
      const row = object(parse(line));
      if (typeof row.id === "number") responses.set(row.id, row.result);
    }
  })();
  const until = async (ready: () => boolean) => {
    for (let attempt = 0; attempt < 300 && !ready(); attempt++) await Bun.sleep(5);
    expect(ready()).toBe(true);
  };
  const request = (id: number, method: string, params: unknown) => {
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    void child.stdin.flush();
  };
  const call = (id: number, name: string, args: unknown) =>
    request(id, "tools/call", { name, arguments: args });
  try {
    request(1, "initialize", { protocolVersion: "2024-11-05" });
    await until(() => responses.has(1));
    expect(object(responses.get(1)).instructions).toContain(
      "Use kite_session_* for every new remote task, including short tasks.",
    );
    expect(object(responses.get(1)).instructions).toContain(
      "If a peer lacks session control v2, report that its gateway needs updating.",
    );
    request(2, "tools/list", {});
    await until(() => responses.has(2));
    const tools = array(object(responses.get(2)).tools).map(object);
    const names = tools.map((tool) => tool.name);
    expect(names).toEqual([
      "kite_session_spawn",
      "kite_session_send",
      "kite_session_answer",
      "kite_session_decide",
      "kite_session_status",
      "kite_session_read",
      "kite_session_list",
      "kite_session_wait_any",
      "kite_session_cancel",
      "kite_session_release",
      "kite_session_title",
      "kite_remote_task",
    ]);
    expect(tools.find((tool) => tool.name === "kite_remote_task")?.description).toContain(
      "Deprecated. Reserved for existing automation.",
    );
    const listSchema = object(tools.find((tool) => tool.name === "kite_session_list")?.inputSchema);
    expect(object(listSchema.properties)).toHaveProperty("query");
    const readSchema = object(tools.find((tool) => tool.name === "kite_session_read")?.inputSchema);
    expect(object(readSchema.properties)).toHaveProperty("recentTurns");
    call(16, "kite_session_list", { peer: "b", includeArchived: true, query: "mcap #792" });
    call(17, "kite_session_read", { peer: "b", sessionId: id, recentTurns: 6, maxBytes: 32768 });
    await until(() => responses.has(16) && responses.has(17));
    expect(object(responses.get(16)).isError).toBe(false);
    expect(object(responses.get(17)).isError).toBe(false);
    expect(listed[0]).toMatchObject({
      _meta: { kite: { includeArchived: true, query: "mcap #792" } },
    });
    expect(reads[0]).toMatchObject({ sessionId: id, recentTurns: 6, maxBytes: 32768 });
    const reply = { peer: "b", sessionId: id, questionId: "form", answers: ["staging"] };
    call(12, "kite_session_answer", reply);
    call(13, "kite_session_answer", { ...reply, parent: caller.managed });
    call(14, "kite_session_answer", { ...reply, peer: "a" });
    await until(() => [12, 13, 14].every((id) => responses.has(id)));
    expect(object(responses.get(12)).isError).toBe(false);
    expect(object(responses.get(13)).isError).toBe(true);
    expect(object(responses.get(14)).isError).toBe(true);
    expect(answered).toEqual([
      { sessionId: id, questionId: "form", answers: ["staging"], parent: caller.managed },
    ]);
    call(15, "kite_session_decide", {
      peer: "b",
      sessionId: id,
      approvalId: "one",
      decision: "decline",
    });
    await until(() => responses.has(15));
    expect(object(responses.get(15)).isError).toBe(false);
    expect(answered[1]).toEqual({
      sessionId: id,
      approvalId: "one",
      decision: "decline",
      parent: caller.managed,
    });
    call(10, "kite_session_spawn", { cwd: dir, provider: "codex" });
    await until(() => responses.has(10));
    expect(object(responses.get(10)).isError).toBe(false);
    expect(object(responses.get(10)).structuredContent).toMatchObject({ peer: "b", sessionId: id });
    expect(created[0]).toMatchObject({
      _meta: { kite: { provider: "codex", delegation: { parent: caller.managed } } },
    });
    call(11, "kite_session_spawn", { cwd: dir });
    await until(() => responses.has(11));
    expect(object(responses.get(11)).isError).toBe(false);
    expect(created[1]).toMatchObject({
      _meta: { kite: { provider: "antigravity", delegation: { parent: caller.managed } } },
    });
    call(18, "kite_session_spawn", { cwd: dir, peer: "b", standalone: true });
    await until(() => responses.has(18));
    expect(object(responses.get(18)).isError).toBe(false);
    expect(object(object(created[2]?._meta).kite).delegation).toEqual({
      spawnedBy: caller.managed,
      policy: "strict",
    });
    // The same MCP process handles different turns without carrying over parameters.
    paramsFixture.current = { provider: "codex", model: "chosen", effort: "low" };
    call(19, "kite_session_spawn", { cwd: dir, peer: "b", standalone: true });
    await until(() => responses.has(19));
    expect(object(object(created[3]?._meta).kite)).toMatchObject({
      provider: "codex",
      model: "chosen",
      effort: "low",
      delegation: { policy: "strict" },
    });
    paramsFixture.current = null;
    call(20, "kite_session_spawn", { cwd: dir, peer: "b", standalone: true });
    await until(() => responses.has(20));
    expect(object(object(created[4]?._meta).kite).provider).toBe("antigravity");
    const targets = [
      { peer: "a", sessionId: id },
      { peer: "b", sessionId: id },
    ];
    for (let i = 3; i < 7; i++) call(i, "kite_session_wait_any", { targets, timeoutMs: 5000 });
    await until(() => waiting === 8);
    call(7, "kite_session_wait_any", { targets, timeoutMs: 5000 });
    call(8, "kite_session_status", { peer: "a", sessionId: id });
    call(9, "kite_session_cancel", { peer: "a", sessionId: id });
    await until(() => [7, 8, 9].every((requestId) => responses.has(requestId)));
    expect(object(responses.get(7)).isError).toBe(true);
    expect(object(responses.get(8)).structuredContent).toMatchObject({ state: "working" });
    expect(object(responses.get(9)).structuredContent).toMatchObject({ state: "working" });
    for (const ready of waits) ready();
    await until(() => [3, 4, 5, 6].every((requestId) => responses.has(requestId)) && closed === 4);
    for (let i = 3; i < 7; i++)
      expect(object(responses.get(i)).structuredContent).toMatchObject({
        peer: "b",
        timedOut: false,
      });
  } finally {
    child.stdin.end();
    child.kill();
    await Promise.allSettled([child.exited, output]);
  }
}, 10_000);

test("ACP serve validates auth modes and defaults to auto loopback + best-effort mesh", async () => {
  const dir = mkdtempSync(join(tmpdir(), "kite-acp-serve-auth-"));
  directories.push(dir);
  const baseEnv: NodeJS.ProcessEnv = {
    ...process.env,
    HOME: dir,
    KITE_AGENT_RESOURCE_CONTROL: "0",
    KITE_ENABLE_DSH: "0",
    KITE_ENABLE_ANTIGRAVITY: "0",
    KITE_ENABLE_PI: "0",
    KITE_TAILSCALE_DISCOVER: "0",
  };
  const invalidAuth = Bun.spawn(
    [
      process.execPath,
      resolve("packages/host/src/cli.ts"),
      "acp",
      "serve",
      "--auth",
      "unknown-mesh",
      "--workspace",
      dir,
    ],
    { env: baseEnv, stdin: "ignore", stdout: "ignore", stderr: "pipe" },
  );
  expect(await invalidAuth.exited).not.toBe(0);
  expect(await new Response(invalidAuth.stderr).text()).toContain("invalid ACP auth mode");

  const conflictingToken = Bun.spawn(
    [
      process.execPath,
      resolve("packages/host/src/cli.ts"),
      "acp",
      "serve",
      "--auth",
      "tailscale",
      "--token-file",
      join(dir, "token"),
      "--workspace",
      dir,
    ],
    { env: baseEnv, stdin: "ignore", stdout: "ignore", stderr: "pipe" },
  );
  expect(await conflictingToken.exited).not.toBe(0);
  expect(await new Response(conflictingToken.stderr).text()).toContain(
    "--token-file cannot be combined with --auth tailscale",
  );

  const health = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
  });
  const child = Bun.spawn(
    [
      process.execPath,
      resolve("packages/host/src/cli.ts"),
      "acp",
      "serve",
      "--workspace",
      dir,
      "--provider",
      "ply",
      "--terminal-path",
      join(dir, "no-herdr"),
    ],
    {
      env: {
        ...baseEnv,
        DEEPSEEK_API_KEY: "owned-fixture",
        KITE_ENABLE_PLY: "1",
        KITE_PLY_MODEL: "fixture-model",
        KITE_PLY_PROVIDER: "fixture",
        KITE_PLY_HEALTH_URL: `http://127.0.0.1:${health.port}/models`,
        KITE_PLY_COMMAND: JSON.stringify([
          process.execPath,
          resolve("packages/host/test/fixtures/native.ts"),
          "ply",
          "--record",
          join(dir, "native.jsonl"),
        ]),
      },
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    },
  );
  try {
    const output = lines(child.stdout, 4096)[Symbol.asyncIterator]();
    const first = await output.next();
    if (first.done) throw new Error(await new Response(child.stderr).text());
    const startup = object(parse(String(first.value)));
    expect(String(startup.url)).toMatch(/^ws:\/\/127\.0\.0\.1:\d+\/acp$/);
    expect(startup.tokenFile).toBe(join(dir, ".config/kite/acp/token"));
    expect(startup.meshUrls).toBeUndefined();
    child.kill("SIGTERM");
    expect(await child.exited).toBe(0);
  } finally {
    if (child.exitCode === null) child.kill("SIGKILL");
    await child.exited;
    health.stop(true);
  }
});

test("probeNativeExecHarness handles realistic >400-byte kite-node --version JSON and respects opt-out", async () => {
  const dir = mkdtempSync(join(tmpdir(), "kite-acp-probe-"));
  directories.push(dir);
  const fullPayload = JSON.stringify({
    version: "0.2.70",
    api: 1,
    backendProtocol: 5,
    harnessApi: 2,
    worktreeApi: 1,
    handoffApi: 1,
    terminalBackends: ["herdr_core", "none"],
    liveUpgrade: 1,
    generationLaunch: 1,
    docsApi: 1,
    desktopApi: 1,
    desktopHandoffApi: 1,
    pushChannels: ["fcm", "ntfy", "unifiedpush"],
    resourceApi: 1,
    execHarnessApi: 1,
    nativeProxyApi: 1,
    notificationApi: 1,
    configurationApi: 2,
    terminalBridgeApi: 2,
  });
  expect(Buffer.byteLength(fullPayload)).toBeGreaterThan(300);

  const fakeNode = join(dir, "kite-node");
  writeFileSync(fakeNode, `#!/bin/sh\nprintf '%s\\n' '${fullPayload}'\n`, { mode: 0o700 });
  const fakeSock = join(dir, "node.sock");

  const env: NodeJS.ProcessEnv = {};
  expect(
    await probeNativeExecHarness({ node: fakeNode, nodeSocket: fakeSock, env, platform: "linux" }),
  ).toBe(true);
  expect(env.KITE_NODE_EXEC_HARNESS).toBe("1");
  expect(env.KITE_NODE_BIN).toBe(fakeNode);
  expect(env.KITE_NODE_SOCKET).toBe(fakeSock);

  // Explicit opt-out or non-Linux never activates native exec-harness.
  const optedOut: NodeJS.ProcessEnv = { KITE_NODE_EXEC_HARNESS: "0" };
  expect(await probeNativeExecHarness({ node: fakeNode, env: optedOut, platform: "linux" })).toBe(
    false,
  );
  expect(optedOut.KITE_NODE_EXEC_HARNESS).toBe("0");
  expect(optedOut.KITE_NODE_BIN).toBeUndefined();

  const darwinEnv: NodeJS.ProcessEnv = {};
  expect(await probeNativeExecHarness({ node: fakeNode, env: darwinEnv, platform: "darwin" })).toBe(
    false,
  );
  expect(darwinEnv.KITE_NODE_EXEC_HARNESS).toBeUndefined();

  // Older binary advertising execHarnessApi: 0 falls back cleanly.
  const legacyNode = join(dir, "kite-node-old");
  writeFileSync(
    legacyNode,
    `#!/bin/sh\nprintf '%s\\n' '${JSON.stringify({ version: "0.2.50", execHarnessApi: 0 })}'\n`,
    { mode: 0o700 },
  );
  const legacyEnv: NodeJS.ProcessEnv = {};
  expect(
    await probeNativeExecHarness({ node: legacyNode, env: legacyEnv, platform: "linux" }),
  ).toBe(false);
  expect(legacyEnv.KITE_NODE_EXEC_HARNESS).toBeUndefined();
});
