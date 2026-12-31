// biome-ignore-all lint/complexity/useLiteralKeys: Verify Owner's private fast-start and reconnect states in isolation.
import { afterEach, beforeEach, expect, test } from "bun:test";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer, type Server, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Readable } from "node:stream";
import {
  array,
  type Model,
  type NativeAdapter,
  type NativeBlock,
  type ObjectValue,
  object,
  parse,
  type SessionRecord,
  type SessionSetting,
  string,
} from "@kite/protocol";
import { lines as readLines, startTicks, tryLock } from "@kite/runtime";
import { RpcError, RpcTimeoutError, TurnCancelled } from "@kite/runtime/rpc";
import { listening } from "@kite/runtime/socket";
import { AcpControl } from "../src/acp-control";
import {
  ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
  type AntigravityCatalogSnapshot,
  antigravityToolPermissionSetting,
  readAntigravityCatalogCache,
  writeAntigravityCatalogCache,
} from "../src/antigravity-catalog";
import { effectiveHarnessCwd, harnessAgent, harnessInfo, pinnedHarnessCwd } from "../src/harness";
import { recoverInterruptedHarness, verifyPinnedCwdIdentity } from "../src/harness-recovery";
import { managedLifecycleFact } from "../src/lifecycle";
import { connectNative } from "../src/native";
import { AcpAdapter } from "../src/native/acp";
import { Owner } from "../src/owner";

const FIXTURE_PATH = resolve("packages/host/test/fixtures/antigravity.ts");

let prevDisableFastStart: string | undefined;
beforeEach(() => {
  prevDisableFastStart = process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
});
afterEach(() => {
  if (prevDisableFastStart === undefined) delete process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START;
  else process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START = prevDisableFastStart;
});

async function startSocketServer(owner: Owner, sockPath: string): Promise<Server> {
  const server = createServer((socket) => owner.attach(socket));
  await new Promise<void>((resolveListen, rejectListen) => {
    server.once("error", rejectListen);
    server.listen(sockPath, resolveListen);
  });
  return server;
}

async function connectRawRpc(sockPath: string): Promise<{
  socket: Socket;
  call: (method: string, params?: ObjectValue) => Promise<ObjectValue>;
  sendRaw: (msg: ObjectValue) => void;
  waitForMessage: (
    predicate: (msg: ObjectValue) => boolean,
    timeoutMs?: number,
  ) => Promise<ObjectValue>;
  close: () => void;
}> {
  const socket = createConnection(sockPath);
  await new Promise<void>((resolveConn, rejectConn) => {
    socket.once("connect", resolveConn);
    socket.once("error", rejectConn);
  });
  let seq = 0;
  const pending = new Map<
    number,
    { resolve: (msg: ObjectValue) => void; reject: (err: Error) => void }
  >();
  const inbox: ObjectValue[] = [];
  const messageWaiters = new Set<{
    predicate: (msg: ObjectValue) => boolean;
    resolve: (msg: ObjectValue) => void;
  }>();
  void (async () => {
    try {
      for await (const line of readLines(
        Readable.toWeb(socket) as ReadableStream<Uint8Array>,
        4 * 1024 * 1024,
      )) {
        const msg = object(parse(line));
        if (typeof msg.id === "number" && !msg.method) {
          const waiter = pending.get(msg.id);
          if (waiter) {
            pending.delete(msg.id);
            waiter.resolve(msg);
          }
          continue;
        }
        let matched = false;
        for (const waiter of [...messageWaiters]) {
          if (waiter.predicate(msg)) {
            messageWaiters.delete(waiter);
            waiter.resolve(msg);
            matched = true;
          }
        }
        if (!matched) inbox.push(msg);
      }
    } catch {
      /* socket closed */
    } finally {
      for (const waiter of pending.values()) waiter.reject(new Error("socket closed"));
      pending.clear();
    }
  })();
  return {
    socket,
    call: (method, params = {}) => {
      const id = ++seq;
      return new Promise<ObjectValue>((resolveCall, rejectCall) => {
        pending.set(id, { resolve: resolveCall, reject: rejectCall });
        socket.write(`${JSON.stringify({ id, method, params })}\n`);
      });
    },
    sendRaw: (msg) => {
      socket.write(`${JSON.stringify(msg)}\n`);
    },
    waitForMessage: (predicate, timeoutMs = 2000) => {
      const existingIdx = inbox.findIndex(predicate);
      if (existingIdx >= 0) {
        const [found] = inbox.splice(existingIdx, 1);
        if (found) return Promise.resolve(found);
      }
      return new Promise<ObjectValue>((resolveWait, rejectWait) => {
        const entry = {
          predicate,
          resolve: (msg: ObjectValue) => {
            clearTimeout(timer);
            resolveWait(msg);
          },
        };
        const timer = setTimeout(() => {
          messageWaiters.delete(entry);
          rejectWait(new Error("timed out waiting for socket message"));
        }, timeoutMs);
        messageWaiters.add(entry);
      });
    },
    close: () => {
      socket.destroy();
    },
  };
}

function makeModel(model: string, efforts: string[] = ["low", "high"]): Model {
  return {
    model,
    displayName: model,
    description: "",
    hidden: false,
    isDefault: true,
    inputModalities: ["text"],
    supportedReasoningEfforts: efforts.map((reasoningEffort) => ({
      reasoningEffort,
      description: reasoningEffort,
    })),
    defaultReasoningEffort: efforts[0] ?? "",
  };
}

function makeModeSetting(currentValue: string): SessionSetting {
  return {
    id: "mode",
    name: "Mode",
    currentValue,
    options: [
      { value: "default", name: "default" },
      { value: "plan", name: "plan" },
    ],
  };
}

function makeMockAdapter(overrides: Partial<NativeAdapter> = {}): NativeAdapter {
  const models = overrides.models ?? [makeModel("gemini-pro", ["low", "high"])];
  return {
    models,
    currentModel: overrides.currentModel ?? models[0]?.model ?? "gemini-pro",
    currentEffort: overrides.currentEffort ?? "low",
    settings: overrides.settings ?? [makeModeSetting("default")],
    alive: overrides.alive ?? (() => true),
    prepare: overrides.prepare ?? (() => {}),
    run: overrides.run ?? (async () => "ok"),
    steer: overrides.steer ?? (async () => false),
    approve: overrides.approve ?? (async () => {}),
    cancel: overrides.cancel ?? (() => {}),
    close: overrides.close ?? (() => {}),
    ...(overrides.configure ? { configure: overrides.configure } : {}),
    ...(overrides.account ? { account: overrides.account } : {}),
    ...(overrides.rateLimits ? { rateLimits: overrides.rateLimits } : {}),
    ...(overrides.skills ? { skills: overrides.skills } : {}),
  };
}

function makeCatalogSnapshot(
  overrides: Partial<AntigravityCatalogSnapshot> = {},
): AntigravityCatalogSnapshot {
  return {
    models: [makeModel("gemini-pro", ["low", "high"])],
    currentModel: "gemini-pro",
    currentEffort: "low",
    mode: makeModeSetting("default"),
    plan: "Google AI Ultra",
    ...overrides,
  };
}

function setupManagedSession(
  harnessRoot: string,
  name: string,
  options: {
    provider?: "antigravity" | "dsh" | "ply" | "pi";
    cwd: string;
    command: string[];
    model?: string;
  },
): { dir: string; threadId: string; owner: Owner } {
  const dir = join(harnessRoot, name);
  mkdirSync(dir, { recursive: true });
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: `${name
        .replace(/[^a-f0-9]/gi, "")
        .padEnd(32, "a")
        .slice(0, 32)}`,
      thread: threadId,
      provider: options.provider ?? "antigravity",
      cwd: options.cwd,
      model: options.model ?? "",
      command: options.command,
    }),
  );
  return { dir, threadId, owner: new Owner(dir) };
}

async function waitFor(
  predicate: () => boolean | Promise<boolean>,
  timeoutMs = 4000,
): Promise<void> {
  const deadline = performance.now() + timeoutMs;
  while (performance.now() < deadline) {
    if (await predicate()) return;
    await Bun.sleep(15);
  }
  expect(await predicate()).toBe(true);
}

test("P1: retrying turn/start, model/list, config/read, and skills/list recovers cleanly after startBackgroundConnect fails", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p1-recover-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- Case A: turn/start retries cleanly after background boot failure ---
    const cmdA = ["env", `HOME=${root}`, "CASE=turn", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdA, makeCatalogSnapshot(), process.env, root);
    const sA = setupManagedSession(harnessDir, "a1", { cwd: root, command: cmdA });
    owners.push(sA.owner);

    const noticesA: Array<{ method: string; params: ObjectValue }> = [];
    sA.owner["notify"] = (method, params) => noticesA.push({ method, params });

    let attemptsA = 0;
    let ranPrompt = false;
    sA.owner["connect"] = async () => {
      attemptsA++;
      if (attemptsA === 1) throw new RpcError(-32000);
      sA.owner["native"] = makeMockAdapter({
        run: async () => {
          ranPrompt = true;
          return "recovered turn reply";
        },
      });
    };

    await sA.owner.initialize();
    await waitFor(() => noticesA.some((n) => n.method === "error"));
    expect(noticesA.find((n) => n.method === "error")?.params).toMatchObject({
      willRetry: false,
      error: {
        message: "Antigravity failed to initialize; inspect login/network and retry",
      },
    });
    expect(
      readAntigravityCatalogCache(cmdA, process.env, ANTIGRAVITY_CATALOG_CACHE_TTL_MS, root),
    ).toBeNull();
    expect(sA.owner["warmCatalog"]).toBeUndefined();
    expect(sA.owner["connectPromise"]).toBeUndefined();

    // Retry turn/start with omitted model/effort so effectiveCurrentModel / effectiveModels / effectiveSettings are exercised.
    const started = object(
      await sA.owner.request("turn/start", {
        threadId: sA.threadId,
        input: [{ type: "text", text: "retry after failure" }],
      }),
    );
    expect(object(started.turn).status).toBe("inProgress");
    await waitFor(
      () => object(parse(readFileSync(join(sA.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(attemptsA).toBe(2);
    expect(ranPrompt).toBe(true);

    // --- Case B: concurrent model/list + config/read recover with a single reconnect ---
    const cmdB = ["env", `HOME=${root}`, "CASE=catalog", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdB, makeCatalogSnapshot(), process.env, root);
    const sB = setupManagedSession(harnessDir, "b2", { cwd: root, command: cmdB });
    owners.push(sB.owner);

    let attemptsB = 0;
    sB.owner["connect"] = async () => {
      attemptsB++;
      if (attemptsB === 1) throw new Error("transient boot failure");
      await Bun.sleep(25);
      sB.owner["native"] = makeMockAdapter({
        models: [makeModel("gemini-4-neon", ["xhigh"])],
        currentModel: "gemini-4-neon",
        currentEffort: "xhigh",
      });
    };

    await sB.owner.initialize();
    await waitFor(
      () => sB.owner["connectPromise"] === undefined && sB.owner["warmCatalog"] === undefined,
    );
    expect(attemptsB).toBe(1);

    const [modelsReply, configReply] = await Promise.all([
      sB.owner.request("model/list", {}),
      sB.owner.request("config/read", {}),
    ]);
    expect(attemptsB).toBe(2);
    expect(array(object(modelsReply).data)).toHaveLength(1);
    expect(object(array(object(modelsReply).data)[0]).model).toBe("gemini-4-neon");
    expect(object(object(configReply).config).model).toBe("gemini-4-neon");
    expect(object(object(configReply).config).model_reasoning_effort).toBe("xhigh");

    // --- Case C: skills/list recovers after background boot failure via serialized reconnect ---
    const cmdC = ["env", `HOME=${root}`, "CASE=skills", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdC, makeCatalogSnapshot(), process.env, root);
    const sC = setupManagedSession(harnessDir, "c3", { cwd: root, command: cmdC });
    owners.push(sC.owner);

    let attemptsC = 0;
    sC.owner["connect"] = async () => {
      attemptsC++;
      if (attemptsC === 1) throw new Error("boot offline");
      await Bun.sleep(20);
      sC.owner["native"] = makeMockAdapter({
        skills: async (cwds) => ({
          data: cwds.map((cwd) => ({
            cwd,
            skills: [
              {
                name: "recovered-skill",
                description: "Live",
                path: "/recovered-skill",
                enabled: true,
              },
            ],
            errors: [],
          })),
        }),
      });
    };

    await sC.owner.initialize();
    await waitFor(
      () => sC.owner["connectPromise"] === undefined && sC.owner["warmCatalog"] === undefined,
    );
    expect(attemptsC).toBe(1);

    const [skills1, skills2] = await Promise.all([
      sC.owner.request("skills/list", { cwds: [root] }),
      sC.owner.request("skills/list", { cwds: [root] }),
    ]);
    expect(attemptsC).toBe(2);
    expect(array(object(array(object(skills1).data)[0]).skills)).toEqual([
      { name: "recovered-skill", description: "Live", path: "/recovered-skill", enabled: true },
    ]);
    expect(skills2).toEqual(skills1);

    // --- Case D: non-antigravity provider still rejects skills/list and rateLimits ---
    const sD = setupManagedSession(harnessDir, "d4", {
      provider: "dsh",
      cwd: root,
      command: ["dsh"],
      model: "deepseek-v4-flash",
    });
    owners.push(sD.owner);
    sD.owner["native"] = makeMockAdapter();
    await expect(sD.owner.request("skills/list", { cwds: [root] })).rejects.toThrow(
      "unsupported harness operation",
    );
    await expect(sD.owner.request("account/rateLimits/read", {})).rejects.toThrow(
      "unsupported harness operation",
    );
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1: per-cwd skills cache miss serves models/config fast while skills/list waits for live connectPromise", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-cwd-skills-"));
  const harnessDir = join(root, "harnesses");
  const projectA = join(root, "project-a");
  const projectB = join(root, "project-b");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(projectA, { recursive: true });
  mkdirSync(projectB, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const cmd = ["env", `HOME=${root}`, process.execPath, FIXTURE_PATH];

  // Seed cache with skills ONLY for projectA.
  writeAntigravityCatalogCache(
    cmd,
    makeCatalogSnapshot({
      skills: [
        { name: "only-in-a", description: "Project A skill", path: "/only-in-a", enabled: true },
      ],
    }),
    process.env,
    projectA,
  );

  const sB = setupManagedSession(harnessDir, "b1", { cwd: projectB, command: cmd });
  let releaseConnect!: () => void;
  const connectGate = new Promise<void>((resolveGate) => {
    releaseConnect = resolveGate;
  });
  sB.owner["connect"] = async () => {
    await connectGate;
    sB.owner["native"] = makeMockAdapter({
      skills: async (cwds) => ({
        data: cwds.map((cwd) => ({
          cwd,
          skills: [
            {
              name: "only-in-b",
              description: "Project B skill",
              path: "/only-in-b",
              enabled: true,
            },
          ],
          errors: [],
        })),
      }),
    });
  };

  try {
    await sB.owner.initialize();
    expect(sB.owner["warmCatalog"]?.skills).toBeUndefined();

    // Models & config return immediately from warmCatalog without waiting for connectGate.
    const models = object(await sB.owner.request("model/list", {}));
    expect(array(models.data)).toHaveLength(1);
    const config = object(await sB.owner.request("config/read", {}));
    expect(object(config.config).model).toBe("gemini-pro");

    // skills/list must NOT resolve with Project A's skills or empty list before connectGate opens.
    let skillsSettled = false;
    const skillsPromise = sB.owner.request("skills/list", { cwds: [projectB] }).then((res) => {
      skillsSettled = true;
      return res;
    });
    await Bun.sleep(40);
    expect(skillsSettled).toBe(false);

    releaseConnect();
    const skills = object(await skillsPromise);
    expect(array(object(array(skills.data)[0]).skills)).toEqual([
      { name: "only-in-b", description: "Project B skill", path: "/only-in-b", enabled: true },
    ]);
  } finally {
    releaseConnect();
    sB.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1: dead native adapter reconnects before model validation on turn/start", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-dead-adapter-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const s = setupManagedSession(harnessDir, "dead1", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });
  let closedOld = 0;
  let reconnectCount = 0;
  let ranNew = false;

  s.owner["native"] = makeMockAdapter({
    models: [makeModel("stale-model", ["low"])],
    currentModel: "stale-model",
    currentEffort: "low",
    alive: () => false,
    close: () => {
      closedOld++;
    },
  });
  s.owner["connect"] = async () => {
    reconnectCount++;
    s.owner["native"] = makeMockAdapter({
      models: [makeModel("fresh-model", ["high"])],
      currentModel: "fresh-model",
      currentEffort: "high",
      run: async () => {
        ranNew = true;
        return "fresh reply";
      },
    });
  };

  try {
    // Stale dead adapter's model must be rejected after reconnecting to the live catalog.
    await expect(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "stale-model",
        effort: "low",
        input: [{ type: "text", text: "should fail validation" }],
      }),
    ).rejects.toThrow("model unavailable");
    expect(closedOld).toBe(1);
    expect(reconnectCount).toBe(1);

    // Live adapter's model succeeds without a second reconnect.
    await s.owner.request("turn/start", {
      threadId: s.threadId,
      model: "fresh-model",
      effort: "high",
      input: [{ type: "text", text: "use fresh model" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(reconnectCount).toBe(1);
    expect(ranNew).toBe(true);
  } finally {
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1: account/rateLimits/read shares in-flight warmUsageRequest even after native connects and handles post-clear antigravity calls", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-usage-dedup-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const s = setupManagedSession(harnessDir, "u1", {
    cwd: root,
    command: [
      "env",
      `HOME=${root}`,
      "KITE_FIXTURE_AGY_SIGNED_IN=1",
      process.execPath,
      FIXTURE_PATH,
    ],
  });

  try {
    // 1. In-flight warmUsageRequest is shared even if native finishes connecting in the meantime.
    let resolveWarm!: (value: ObjectValue) => void;
    const warmPromise = new Promise<ObjectValue>((r) => {
      resolveWarm = r;
    });
    s.owner["warmUsageRequest"] = warmPromise.finally(() => {
      s.owner["warmUsageRequest"] = undefined;
    });

    let nativeRateLimitsCalls = 0;
    s.owner["native"] = makeMockAdapter({
      rateLimits: async () => {
        nativeRateLimitsCalls++;
        return { rateLimits: { limitId: "native" }, buckets: [] };
      },
    });

    const sharedCall = s.owner.request("account/rateLimits/read", {});
    resolveWarm({ rateLimits: { limitId: "warm" }, buckets: [] });
    expect(await sharedCall).toEqual({ rateLimits: { limitId: "warm" }, buckets: [] });
    expect(nativeRateLimitsCalls).toBe(0);

    // 2. Once warmUsageRequest clears, subsequent calls delegate to native.rateLimits().
    expect(await s.owner.request("account/rateLimits/read", {})).toEqual({
      rateLimits: { limitId: "native" },
      buckets: [],
    });
    expect(nativeRateLimitsCalls).toBe(1);

    // 3. When native is absent and warmCatalog is cleared on antigravity, rateLimits still reads via CLI.
    s.owner["native"] = undefined;
    s.owner["warmCatalog"] = undefined;
    const directUsage = object(await s.owner.request("account/rateLimits/read", {}));
    expect(array(directUsage.buckets).length).toBeGreaterThan(0);
  } finally {
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2: startBackgroundConnect and requestLocked('initialize') preserve terminal state.json statuses instead of clobbering to idle", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-terminal-status-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const cmd = ["env", `HOME=${root}`, process.execPath, FIXTURE_PATH];

  writeAntigravityCatalogCache(
    cmd,
    makeCatalogSnapshot({ mode: makeModeSetting("default") }),
    process.env,
    root,
  );
  const s = setupManagedSession(harnessDir, "term1", { cwd: root, command: cmd });
  let releaseConnect!: () => void;
  const connectGate = new Promise<void>((r) => {
    releaseConnect = r;
  });
  let connectStep = 0;
  let currentAdapterAlive = true;

  s.owner["connect"] = async () => {
    connectStep++;
    if (connectStep === 1) {
      await connectGate;
      s.owner["native"] = makeMockAdapter({
        settings: [makeModeSetting("plan")],
        alive: () => currentAdapterAlive,
        run: async () => "turn done",
      });
      return;
    }
    if (connectStep === 2) {
      currentAdapterAlive = true;
      s.owner["native"] = makeMockAdapter({
        settings: [makeModeSetting("default")],
        alive: () => currentAdapterAlive,
        run: async () => {
          throw new Error("boom during turn");
        },
      });
      return;
    }
    currentAdapterAlive = true;
    s.owner["native"] = makeMockAdapter({
      settings: [makeModeSetting("plan")],
      alive: () => currentAdapterAlive,
    });
  };

  const readState = () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8")));

  try {
    // 1. Turn 1 starts during WARM_BOOTING and is cancelled BEFORE background boot finishes.
    await s.owner.initialize();
    const t1 = object(
      await s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "cancel before boot completes" }],
      }),
    );
    await s.owner.request("turn/interrupt", {
      threadId: s.threadId,
      turnId: string(object(t1.turn).id),
    });
    await waitFor(() => readState().status === "cancelled");

    // Background boot completes with changed settings ("plan" vs "default") -> must keep "cancelled"!
    releaseConnect();
    await waitFor(() => s.owner["connectPromise"] === undefined);
    expect(readState()).toMatchObject({
      status: "cancelled",
      last_turn_status: "interrupted",
      session_settings: { mode: "plan" },
    });

    // 2. Turn 2 completes ("done"), native dies, then RPC initialize reconnects with changed settings -> keeps "done"!
    await s.owner.request("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "complete turn" }],
    });
    await waitFor(() => readState().status === "done");
    currentAdapterAlive = false;
    await s.owner.request("initialize", {});
    expect(readState()).toMatchObject({
      status: "done",
      last_turn_status: "completed",
      session_settings: { mode: "default" },
    });

    // 3. Turn 3 fails ("failed"), native dies, then RPC initialize reconnects with changed settings -> keeps "failed"!
    await s.owner.request("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "fail turn" }],
    });
    await waitFor(() => readState().status === "failed");
    currentAdapterAlive = false;
    await s.owner.request("initialize", {});
    expect(readState()).toMatchObject({
      status: "failed",
      last_turn_status: "failed",
      session_settings: { mode: "plan" },
    });
  } finally {
    releaseConnect();
    s.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2: ensureConnected(true) direct reconnect cancels promptly on turn/interrupt and surfaces actionable boot errors", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-cancel-boot-err-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- Case A: direct reconnect inside run() (no pre-existing connectPromise) cancels promptly ---
    const sCancel = setupManagedSession(harnessDir, "c1", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sCancel.owner);

    let alive = true;
    let releaseFirstItem!: () => void;
    const firstItemGate = new Promise<void>((r) => {
      releaseFirstItem = r;
    });
    let reconnectStarted = false;
    let rejectHangingReconnect!: (err: Error) => void;
    const hangingReconnect = new Promise<void>((_resolve, reject) => {
      rejectHangingReconnect = reject;
    });

    sCancel.owner["native"] = makeMockAdapter({
      alive: () => alive,
      run: async () => {
        await firstItemGate;
        // Adapter dies right as first item finishes, forcing queued item 2 into direct ensureConnected(true).
        alive = false;
        return "first item done";
      },
    });
    sCancel.owner["connect"] = async () => {
      reconnectStarted = true;
      await hangingReconnect;
    };

    const started = object(
      await sCancel.owner.request("turn/start", {
        threadId: sCancel.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "item 1" }],
      }),
    );
    const turnId = string(object(started.turn).id);
    // Queue follow-up item so loop iteration 2 triggers direct reconnect via ensureConnected(true).
    await sCancel.owner.request("turn/start", {
      threadId: sCancel.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "item 2" }],
    });
    releaseFirstItem();
    await waitFor(() => reconnectStarted);
    expect(sCancel.owner["connectPromise"]).toBeDefined();

    const tInt = performance.now();
    await sCancel.owner.request("turn/interrupt", { threadId: sCancel.threadId, turnId });
    await waitFor(
      () =>
        object(parse(readFileSync(join(sCancel.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    expect(performance.now() - tInt).toBeLessThan(1000);
    // Rejecting the abandoned reconnect later must not trigger an unhandled promise rejection.
    rejectHangingReconnect(new Error("abandoned reconnect"));
    await waitFor(() => sCancel.owner["connectPromise"] === undefined);

    // --- Case B: boot failure during Turn 1 surfaces actionable init error; timeout keeps timeout message ---
    const cmdErr = ["env", `HOME=${root}`, "CASE=boot-err", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdErr, makeCatalogSnapshot(), process.env, root);
    const sErr = setupManagedSession(harnessDir, "e1", { cwd: root, command: cmdErr });
    owners.push(sErr.owner);
    const errNotices: Array<{ method: string; params: ObjectValue }> = [];
    sErr.owner["notify"] = (method, params) => errNotices.push({ method, params });

    let releaseBootFail!: () => void;
    const bootFailGate = new Promise<void>((r) => {
      releaseBootFail = r;
    });
    let errAttempt = 0;
    sErr.owner["connect"] = async () => {
      errAttempt++;
      if (errAttempt === 1) {
        await bootFailGate;
        throw new RpcError(-32000);
      }
      sErr.owner["native"] = makeMockAdapter({
        run: async () => "recovered after turn 1 boot failure",
      });
    };

    await sErr.owner.initialize();
    await sErr.owner.request("turn/start", {
      threadId: sErr.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "turn 1 during failing boot" }],
    });
    releaseBootFail();
    await waitFor(
      () => object(parse(readFileSync(join(sErr.dir, "state.json"), "utf8"))).status === "failed",
    );
    const failedState = object(parse(readFileSync(join(sErr.dir, "state.json"), "utf8")));
    expect(failedState.last_error).toEqual({
      message: "Antigravity failed to initialize; inspect login/network and retry",
    });
    const completedNotice = errNotices.find((n) => n.method === "turn/completed");
    expect(object(completedNotice?.params.turn).error).toEqual({
      message: "Antigravity failed to initialize; inspect login/network and retry",
    });
    // No duplicate standalone "error" notification while the turn itself reported the failure.
    expect(errNotices.filter((n) => n.method === "error")).toHaveLength(0);

    // Retrying Turn 2 on the same Owner recovers cleanly!
    await sErr.owner.request("turn/start", {
      threadId: sErr.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "turn 2 retry" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sErr.dir, "state.json"), "utf8"))).status === "done",
    );

    // --- Case C: RpcTimeoutError during boot preserves the timeout message ---
    const cmdTimeout = ["env", `HOME=${root}`, "CASE=boot-timeout", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdTimeout, makeCatalogSnapshot(), process.env, root);
    const sTimeout = setupManagedSession(harnessDir, "t1", { cwd: root, command: cmdTimeout });
    owners.push(sTimeout.owner);
    let releaseTimeout!: () => void;
    const timeoutGate = new Promise<void>((r) => {
      releaseTimeout = r;
    });
    sTimeout.owner["connect"] = async () => {
      await timeoutGate;
      throw new RpcTimeoutError();
    };
    await sTimeout.owner.initialize();
    await sTimeout.owner.request("turn/start", {
      threadId: sTimeout.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "turn during boot timeout" }],
    });
    releaseTimeout();
    await waitFor(
      () =>
        object(parse(readFileSync(join(sTimeout.dir, "state.json"), "utf8"))).status === "failed",
    );
    expect(
      object(parse(readFileSync(join(sTimeout.dir, "state.json"), "utf8"))).last_error,
    ).toEqual({
      message: "Harness turn timed out; inspect the conversation before continuing",
    });

    // --- Case D: normal post-connect turn failure preserves the generic turn failure message ---
    const sRunErr = setupManagedSession(harnessDir, "r1", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sRunErr.owner);
    sRunErr.owner["native"] = makeMockAdapter({
      run: async () => {
        throw new Error("runtime model error");
      },
    });
    await sRunErr.owner.request("turn/start", {
      threadId: sRunErr.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "post-connect failure" }],
    });
    await waitFor(
      () =>
        object(parse(readFileSync(join(sRunErr.dir, "state.json"), "utf8"))).status === "failed",
    );
    expect(object(parse(readFileSync(join(sRunErr.dir, "state.json"), "utf8"))).last_error).toEqual(
      {
        message: "Harness turn failed; inspect the conversation before retrying",
      },
    );
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2: turn/interrupt cancels promptly even when model/list, config/read, turn/steer, and turn/start arrive during a hanging mid-turn reconnect", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-no-starve-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const s = setupManagedSession(harnessDir, "ns1", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });

  let alive = true;
  let releaseFirstItem!: () => void;
  const firstItemGate = new Promise<void>((r) => {
    releaseFirstItem = r;
  });
  let reconnectStarted = false;
  let rejectHangingReconnect!: (err: Error) => void;
  const hangingReconnect = new Promise<void>((_resolve, reject) => {
    rejectHangingReconnect = reject;
  });
  let adapterRuns = 0;

  s.owner["native"] = makeMockAdapter({
    alive: () => alive,
    run: async () => {
      adapterRuns++;
      await firstItemGate;
      alive = false;
      return "item 1 done";
    },
  });
  s.owner["connect"] = async () => {
    reconnectStarted = true;
    await hangingReconnect;
  };

  try {
    const started = object(
      await s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "item 1" }],
      }),
    );
    const turnId = string(object(started.turn).id);
    // Queue item 2 so loop iteration 2 triggers mid-turn direct ensureConnected(true).
    await s.owner.request("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "item 2" }],
    });
    releaseFirstItem();
    await waitFor(() => reconnectStarted);
    expect(s.owner["connectPromise"]).toBeDefined();

    // _kiteRequireIdle: true must reject immediately without awaiting the hanging reconnect.
    const tRequireIdle = performance.now();
    await expect(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        _kiteRequireIdle: true,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "must reject immediately" }],
      }),
    ).rejects.toThrow("remote session already has an active turn");
    expect(performance.now() - tRequireIdle).toBeLessThan(500);

    // Fire concurrent catalog reads + steer + follow-up turn/start during hanging reconnect.
    let modelsSettled = false;
    let configSettled = false;
    const captureError = (promise: Promise<unknown>, onSettled?: () => void) =>
      promise.then(
        () => {
          onSettled?.();
          return null;
        },
        (error: unknown) => {
          onSettled?.();
          return error instanceof Error ? error.message : String(error);
        },
      );
    const modelsResult = captureError(s.owner.request("model/list", {}), () => {
      modelsSettled = true;
    });
    const configResult = captureError(s.owner.request("config/read", {}), () => {
      configSettled = true;
    });
    const steerResult = captureError(
      s.owner.request("turn/steer", {
        threadId: s.threadId,
        expectedTurnId: turnId,
        input: [{ type: "text", text: "steer while reconnecting" }],
      }),
    );
    const followUpResult = captureError(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "follow-up while reconnecting" }],
      }),
    );
    await Bun.sleep(30);

    // turn/interrupt must NOT be starved by any of the waiting requests above.
    const tInt = performance.now();
    await s.owner.request("turn/interrupt", { threadId: s.threadId, turnId });
    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    expect(await steerResult).toBe("turn expired");
    expect(await followUpResult).toBe("turn interrupted");
    expect(performance.now() - tInt).toBeLessThan(1000);
    // No surprise Turn 2 started after Stop, and catalog reads did not starve interrupt.
    expect(s.owner["turn"]).toBeUndefined();
    expect(adapterRuns).toBe(1);
    expect(modelsSettled).toBe(false);
    expect(configSettled).toBe(false);

    // Rejecting the abandoned reconnect settles model/list and config/read with connectError.
    rejectHangingReconnect(new Error("abandoned mid-turn reconnect"));
    expect(await modelsResult).toBe("abandoned mid-turn reconnect");
    expect(await configResult).toBe("abandoned mid-turn reconnect");
    await waitFor(() => s.owner["connectPromise"] === undefined);
  } finally {
    rejectHangingReconnect(new Error("cleanup"));
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1: post-failure pre-finish window surfaces connectError instead of native adapter unavailable", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-prefinish-err-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const s = setupManagedSession(harnessDir, "pf1", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });

  try {
    s.owner["turn"] = "turn-prefinish-1";
    s.owner["native"] = undefined;
    s.owner["warmCatalog"] = undefined;
    s.owner["connectPromise"] = undefined;
    s.owner["connectError"] = new Error("auth token expired");

    await expect(s.owner.request("model/list", {})).rejects.toThrow("auth token expired");
    await expect(s.owner.request("config/read", {})).rejects.toThrow("auth token expired");
    await expect(
      s.owner.request("turn/steer", {
        threadId: s.threadId,
        expectedTurnId: "turn-prefinish-1",
        input: [{ type: "text", text: "steer" }],
      }),
    ).rejects.toThrow("auth token expired");
    await expect(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "append" }],
      }),
    ).rejects.toThrow("auth token expired");
    await expect(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        _kiteRequireIdle: true,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "require idle" }],
      }),
    ).rejects.toThrow("remote session already has an active turn");
  } finally {
    s.owner["turn"] = undefined;
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2: connectNative with pre-aborted AbortSignal rejects immediately without spawning or leaking unhandled rejections", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-native-preabort-"));
  const unhandled: unknown[] = [];
  const onUnhandled = (reason: unknown) => {
    unhandled.push(reason);
  };
  process.on("unhandledRejection", onUnhandled);
  try {
    const controller = new AbortController();
    controller.abort();

    for (const provider of ["antigravity", "dsh", "ply", "pi"] as const) {
      const marker = join(root, `spawned-${provider}`);
      let checkModelsCalled = false;
      await expect(
        connectNative(
          provider,
          {
            command: [
              process.execPath,
              "-e",
              `require("node:fs").writeFileSync(${JSON.stringify(marker)}, "spawned");`,
            ],
            cwd: root,
            model: "gemini-pro",
            route: "fixture",
            event: () => {},
            permission: () => {},
            persist: () => {},
          },
          async () => {
            checkModelsCalled = true;
          },
          controller.signal,
        ),
      ).rejects.toThrow("harness connection aborted");
      expect(checkModelsCalled).toBe(false);
      await Bun.sleep(40);
      expect(existsSync(marker)).toBe(false);
    }

    await Bun.sleep(50);
    expect(unhandled).toHaveLength(0);
  } finally {
    process.off("unhandledRejection", onUnhandled);
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1 #1: real Unix socket does not head-of-line block turn/interrupt behind slow skills/list during 4.2s boot", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-hol-sock-"));
  const harnessDir = join(root, "harnesses");
  const projectA = join(root, "project-a");
  const projectB = join(root, "project-b");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(projectA, { recursive: true });
  mkdirSync(projectB, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  // Fixture sleeps 4.2s on ensureBooted when cwd === HOME. Seed cached models ONLY for projectA
  // so projectB warm-starts models fast while skills/list blocks on the 4.2s boot.
  const slowCmd = [
    "env",
    `HOME=${projectB}`,
    "KITE_FIXTURE_AGY_SIGNED_IN=1",
    "KITE_FIXTURE_AGY_SLOW_LOGIN=1",
    process.execPath,
    FIXTURE_PATH,
  ];
  writeAntigravityCatalogCache(
    slowCmd,
    makeCatalogSnapshot({
      skills: [{ name: "skill-a", description: "Only A", path: "/skill-a", enabled: true }],
    }),
    process.env,
    projectA,
  );

  const s = setupManagedSession(harnessDir, "hol1", { cwd: projectB, command: slowCmd });
  let server: Server | undefined;
  let client: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    await s.owner.initialize();
    expect(s.owner["warmCatalog"]).toBeDefined();
    expect(s.owner["warmCatalog"]?.skills).toBeUndefined();

    const sockPath = join(s.dir, "owner.sock");
    server = await startSocketServer(s.owner, sockPath);
    client = await connectRawRpc(sockPath);

    const initReply = await client.call("initialize", {});
    expect(object(object(initReply.result).serverInfo).name).toBe("kite-harness");

    const started = await client.call("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "should never reach session/prompt" }],
    });
    const turnId = string(object(object(started.result).turn).id);

    // Wait until the real antigravity fixture process is live and mid-4.2s session/new boot.
    await waitFor(
      () =>
        existsSync(join(projectB, "agy-fixture-methods")) &&
        readFileSync(join(projectB, "agy-fixture-methods"), "utf8").includes("session/new"),
      2000,
    );

    // On the SAME socket, send slow skills/list FIRST, then thread/turns/list and turn/interrupt.
    let skillsSettled = false;
    const skillsPromise = client
      .call("skills/list", { cwds: [projectB] })
      .then((res) => {
        skillsSettled = true;
        return res;
      })
      .catch(() => {
        skillsSettled = true;
        return undefined;
      });

    const t0 = performance.now();
    const turnsPromise = client.call("thread/turns/list", { threadId: s.threadId });
    const interruptPromise = client.call("turn/interrupt", { threadId: s.threadId, turnId });

    const [turnsReply, interruptReply] = await Promise.all([turnsPromise, interruptPromise]);
    const elapsedMs = performance.now() - t0;

    expect(interruptReply.error).toBeUndefined();
    expect(turnsReply.error).toBeUndefined();
    expect(elapsedMs).toBeLessThan(1000);
    expect(skillsSettled).toBe(false);

    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "cancelled",
      1500,
    );
    expect(existsSync(join(projectB, "agy-fixture-prompts"))).toBe(false);

    client.close();
    await skillsPromise;
  } finally {
    client?.close();
    server?.close();
    s.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P1 #3: protocol-2 sessions without native.json skip migrationContext on reopen (cancelled/queued, 600 KiB failed), while legacy protocol-1 still migrates", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p1-migration-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- Repro A: cancelled Turn 1 + queued Turn 2 before native.json never leak into migrationContext ---
    const cmdA = ["env", `HOME=${root}`, "CASE=mig-a", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdA, makeCatalogSnapshot(), process.env, root);
    const sA = setupManagedSession(harnessDir, "miga", { cwd: root, command: cmdA });
    owners.push(sA.owner);

    let releaseBootA!: () => void;
    const bootGateA = new Promise<void>((r) => {
      releaseBootA = r;
    });
    sA.owner["connect"] = async () => {
      await bootGateA;
    };

    await sA.owner.initialize();
    const t1 = object(
      await sA.owner.request("turn/start", {
        threadId: sA.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "first cancelled" }],
      }),
    );
    await sA.owner.request("turn/start", {
      threadId: sA.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "second queued" }],
    });
    await sA.owner.request("turn/interrupt", {
      threadId: sA.threadId,
      turnId: string(object(t1.turn).id),
    });
    await waitFor(
      () => object(parse(readFileSync(join(sA.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    expect(existsSync(join(sA.dir, "native.json"))).toBe(false);
    sA.owner.close();
    releaseBootA();

    // Reopen Owner: migration must be undefined and Turn 2 must NOT receive cancelled/queued prompts.
    const reopenedA = new Owner(sA.dir);
    owners.push(reopenedA);
    expect(reopenedA["migration"]).toBeUndefined();
    let capturedBlocks: NativeBlock[] = [];
    reopenedA["native"] = makeMockAdapter({
      run: async (blocks) => {
        capturedBlocks = blocks;
        return "clean reply";
      },
    });
    await reopenedA.request("turn/start", {
      threadId: sA.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "fresh turn two" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sA.dir, "state.json"), "utf8"))).status === "done",
    );
    const serialized = JSON.stringify(capturedBlocks);
    expect(serialized).toContain("fresh turn two");
    expect(serialized).not.toContain("Earlier public conversation");
    expect(serialized).not.toContain("first cancelled");
    expect(serialized).not.toContain("second queued");

    // --- Repro B: 600 KiB Turn 1 that fails login during boot does NOT brick reopen ---
    const cmdB = ["env", `HOME=${root}`, "CASE=mig-b", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdB, makeCatalogSnapshot(), process.env, root);
    const sB = setupManagedSession(harnessDir, "migb", { cwd: root, command: cmdB });
    owners.push(sB.owner);
    let releaseBootB!: () => void;
    const bootGateB = new Promise<void>((r) => {
      releaseBootB = r;
    });
    sB.owner["connect"] = async () => {
      await bootGateB;
      throw new RpcError(-32000);
    };
    await sB.owner.initialize();
    await sB.owner.request("turn/start", {
      threadId: sB.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "x".repeat(600 * 1024) }],
    });
    releaseBootB();
    await waitFor(
      () => object(parse(readFileSync(join(sB.dir, "state.json"), "utf8"))).status === "failed",
    );
    expect(existsSync(join(sB.dir, "native.json"))).toBe(false);
    sB.owner.close();

    const reopenedB = new Owner(sB.dir);
    owners.push(reopenedB);
    expect(reopenedB["migration"]).toBeUndefined();

    // --- Genuine legacy protocol-1 session still loads migrationContext ---
    const legacyDir = join(harnessDir, "leg1");
    mkdirSync(legacyDir, { recursive: true });
    const legacyThread = crypto.randomUUID();
    writeFileSync(
      join(legacyDir, "session.json"),
      JSON.stringify({
        id: "1".repeat(32),
        thread: legacyThread,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: [process.execPath, FIXTURE_PATH],
      }),
    );
    writeFileSync(
      join(legacyDir, "state.json"),
      JSON.stringify({ protocol: 1, status: "done", revision: 1, pid: 1, start_ticks: "1" }),
    );
    writeFileSync(
      join(legacyDir, "history.jsonl"),
      `${JSON.stringify({
        id: "old-1",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "text", text: "legacy context message" }],
        },
      })}\n`,
    );
    const legacyOwner = new Owner(legacyDir);
    owners.push(legacyOwner);
    expect(legacyOwner["migration"]).toContain("legacy context message");
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #4: new socket initialize succeeds during active mid-turn reconnect so backendRpc can interrupt", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-init-reconnect-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const s = setupManagedSession(harnessDir, "p24", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });

  let alive = true;
  let releaseFirst!: () => void;
  const firstGate = new Promise<void>((r) => {
    releaseFirst = r;
  });
  let reconnectStarted = false;
  let rejectReconnect!: (err: Error) => void;
  const hangingReconnect = new Promise<void>((_res, rej) => {
    rejectReconnect = rej;
  });

  s.owner["native"] = makeMockAdapter({
    alive: () => alive,
    run: async () => {
      await firstGate;
      alive = false;
      return "first done";
    },
  });
  s.owner["connect"] = async () => {
    reconnectStarted = true;
    await hangingReconnect;
  };

  let server: Server | undefined;
  let newClient: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    const started = object(
      await s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "item 1" }],
      }),
    );
    const turnId = string(object(started.turn).id);
    await s.owner.request("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "item 2" }],
    });
    releaseFirst();
    await waitFor(() => reconnectStarted);
    expect(s.owner["native"]).toBeUndefined();
    expect(s.owner["warmCatalog"]).toBeUndefined();
    expect(s.owner["connectPromise"]).toBeDefined();

    const sockPath = join(s.dir, "owner.sock");
    server = await startSocketServer(s.owner, sockPath);
    newClient = await connectRawRpc(sockPath);

    const t0 = performance.now();
    const initReply = await newClient.call("initialize", {});
    expect(initReply.error).toBeUndefined();
    expect(object(object(initReply.result).serverInfo).name).toBe("kite-harness");

    const intReply = await newClient.call("turn/interrupt", { threadId: s.threadId, turnId });
    expect(intReply.error).toBeUndefined();
    expect(performance.now() - t0).toBeLessThan(1000);
    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    rejectReconnect(new Error("abandoned"));
    await waitFor(() => s.owner["connectPromise"] === undefined);
  } finally {
    rejectReconnect(new Error("cleanup"));
    newClient?.close();
    server?.close();
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #5: concurrent reads during persistent login failure share one connect attempt instead of chaining sequential spawns", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-dedup-fail-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const cmd = ["env", `HOME=${root}`, "CASE=p25", process.execPath, FIXTURE_PATH];
  writeAntigravityCatalogCache(cmd, makeCatalogSnapshot(), process.env, root);
  const s = setupManagedSession(harnessDir, "p25", { cwd: root, command: cmd });

  let spawns = 0;
  s.owner["connect"] = async () => {
    spawns++;
    await Bun.sleep(30);
    throw new RpcError(-32000);
  };

  try {
    await s.owner.initialize();
    await waitFor(
      () => s.owner["connectPromise"] === undefined && s.owner["warmCatalog"] === undefined,
    );
    expect(spawns).toBe(1);

    const settled = await Promise.allSettled([
      s.owner.request("model/list", {}),
      s.owner.request("config/read", {}),
      s.owner.request("skills/list", { cwds: [root] }),
      s.owner.request("initialize", {}),
    ]);
    for (const outcome of settled) expect(outcome.status).toBe("rejected");
    // All 4 concurrent reads shared ONE retry attempt (total = 1 initial background + 1 shared retry).
    expect(spawns).toBe(2);
  } finally {
    s.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #8: warm-cached skills/list matches normalized realpath cwd and omits skills for unrelated cwds", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-multicwd-"));
  const harnessDir = join(root, "harnesses");
  const realDir = join(root, "project with space ");
  const linkDir = join(root, "project-link");
  const otherDir = join(root, "unrelated-project");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(realDir, { recursive: true });
  mkdirSync(otherDir, { recursive: true });
  symlinkSync(realDir, linkDir);

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const cmd = ["env", `HOME=${root}`, "CASE=p28", process.execPath, FIXTURE_PATH];
  writeAntigravityCatalogCache(
    cmd,
    makeCatalogSnapshot({
      skills: [{ name: "workspace-skill", description: "Scoped", path: "/ws", enabled: true }],
    }),
    process.env,
    realDir,
  );
  const s = setupManagedSession(harnessDir, "p28", { cwd: linkDir, command: cmd });
  let releaseConnect!: () => void;
  const gate = new Promise<void>((r) => {
    releaseConnect = r;
  });
  s.owner["connect"] = async () => {
    await gate;
    s.owner["native"] = makeMockAdapter();
  };

  try {
    await s.owner.initialize();
    const reply = object(
      await s.owner.request("skills/list", { cwds: [realDir, linkDir, otherDir] }),
    );
    const rows = array(reply.data).map(object);
    expect(rows).toHaveLength(3);
    expect(rows[0]).toEqual({
      cwd: realDir,
      skills: [{ name: "workspace-skill", description: "Scoped", path: "/ws", enabled: true }],
      errors: [],
    });
    expect(rows[1]).toEqual({
      cwd: linkDir,
      skills: [{ name: "workspace-skill", description: "Scoped", path: "/ws", enabled: true }],
      errors: [],
    });
    expect(rows[2]).toEqual({
      cwd: otherDir,
      skills: [],
      errors: [{ message: "skills are only available for the session working directory" }],
    });
  } finally {
    releaseConnect();
    s.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #11: cancelled boot selection and stale-model failures do not override live state.json or poison omitted-model retries", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-selection-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- Repro A: Turn 1 requesting tool_permission="default" cancelled during boot keeps live "turbo" in state.json ---
    const cmdA = ["env", `HOME=${root}`, "CASE=p211a", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdA, makeCatalogSnapshot(), process.env, root);
    const sA = setupManagedSession(harnessDir, "p211a", { cwd: root, command: cmdA });
    owners.push(sA.owner);

    let releaseBootA!: () => void;
    const bootGateA = new Promise<void>((r) => {
      releaseBootA = r;
    });
    sA.owner["connect"] = async () => {
      await bootGateA;
      sA.owner["native"] = makeMockAdapter({
        settings: [makeModeSetting("default"), antigravityToolPermissionSetting(true)],
      });
    };

    await sA.owner.initialize();
    const t1 = object(
      await sA.owner.request("turn/start", {
        threadId: sA.threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "cancelled before configure" }],
      }),
    );
    await sA.owner.request("turn/interrupt", {
      threadId: sA.threadId,
      turnId: string(object(t1.turn).id),
    });
    await waitFor(
      () => object(parse(readFileSync(join(sA.dir, "state.json"), "utf8"))).status === "cancelled",
    );

    releaseBootA();
    await waitFor(() => sA.owner["connectPromise"] === undefined);
    expect(
      object(parse(readFileSync(join(sA.dir, "state.json"), "utf8"))).session_settings,
    ).toEqual({
      mode: "default",
      tool_permission: "turbo",
    });

    // --- Repro B: stale cached model fails Turn 1, omitted-model Turn 2 uses live default model ---
    const cmdB = ["env", `HOME=${root}`, "CASE=p211b", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(
      cmdB,
      makeCatalogSnapshot({
        models: [makeModel("stale-cached-model", ["low"])],
        currentModel: "stale-cached-model",
        currentEffort: "low",
      }),
      process.env,
      root,
    );
    const sB = setupManagedSession(harnessDir, "p211b", { cwd: root, command: cmdB });
    owners.push(sB.owner);

    let releaseBootB!: () => void;
    const bootGateB = new Promise<void>((r) => {
      releaseBootB = r;
    });
    let ranModel = "";
    let ranEffort = "";
    sB.owner["connect"] = async () => {
      await bootGateB;
      sB.owner["native"] = makeMockAdapter({
        models: [makeModel("live-model", ["high"])],
        currentModel: "live-model",
        currentEffort: "high",
        run: async (_blocks, model, effort) => {
          ranModel = model;
          ranEffort = effort;
          return "live reply";
        },
      });
    };

    await sB.owner.initialize();
    await sB.owner.request("turn/start", {
      threadId: sB.threadId,
      model: "stale-cached-model",
      effort: "low",
      input: [{ type: "text", text: "fails live validation" }],
    });
    releaseBootB();
    await waitFor(
      () => object(parse(readFileSync(join(sB.dir, "state.json"), "utf8"))).status === "failed",
    );

    // Retry Turn 2 with omitted model & effort: must NOT inherit poisoned "stale-cached-model".
    await sB.owner.request("turn/start", {
      threadId: sB.threadId,
      input: [{ type: "text", text: "retry with omitted model" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sB.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(ranModel).toBe("live-model");
    expect(ranEffort).toBe("high");
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #12: AcpAdapter restart/withCancelAbort aborts promptly on cancel and Owner finishes cancelled turns as interrupted", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-cancel-restart-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });

  // Subclass exercising AcpAdapter.restart() + withCancelAbort() against a subprocess that ignores SIGTERM.
  class StubAcpAdapter extends AcpAdapter {
    constructor(command: string[]) {
      super(
        {
          command,
          cwd: root,
          model: "",
          route: "",
          event: () => {},
          permission: () => {},
          persist: () => {},
        },
        null,
      );
    }
    async run(): Promise<undefined> {
      return undefined;
    }
    async doRestart(command: string[]): Promise<void> {
      await this.restart(command);
    }
    async doCancellableInit(): Promise<void> {
      await this.withCancelAbort(async () => {
        await this.rpc.call("initialize", {}, 15_000);
      });
    }
  }

  const readyFile = join(root, "sigterm-trapped");
  const stubbornCmd = ["sh", "-c", 'trap "" TERM; printf ready > "$1"; sleep 30', "_", readyFile];
  const quietCmd = ["sh", "-c", "sleep 30"];

  const adapter1 = new StubAcpAdapter(stubbornCmd);
  const adapter2 = new StubAcpAdapter(quietCmd);
  const s = setupManagedSession(harnessDir, "p212", { cwd: root, command: quietCmd });

  try {
    // Wait until the subprocess has installed its SIGTERM trap so restart() blocks on child.exited.
    await waitFor(() => existsSync(readyFile), 2000);

    // 1. restart() waiting on a slow-to-exit subprocess aborts promptly with TurnCancelled on cancel().
    const tRestart = performance.now();
    const restartPromise = adapter1.doRestart(quietCmd);
    setTimeout(() => adapter1.cancel(), 40);
    await expect(restartPromise).rejects.toBeInstanceOf(TurnCancelled);
    expect(performance.now() - tRestart).toBeLessThan(1000);

    // 2. withCancelAbort() waiting on an unresponsive initialize RPC aborts immediately on cancel().
    const tInit = performance.now();
    const initPromise = adapter2.doCancellableInit();
    setTimeout(() => adapter2.cancel(), 40);
    await expect(initPromise).rejects.toBeInstanceOf(TurnCancelled);
    expect(performance.now() - tInit).toBeLessThan(1000);

    // 3. In Owner.run(), if cancellation causes configure() to throw a non-TurnCancelled connection error,
    // Owner still finishes as "interrupted" with null error (never "failed").
    const notices: Array<{ method: string; params: ObjectValue }> = [];
    s.owner["notify"] = (method, params) => notices.push({ method, params });
    let rejectConfigure!: (err: Error) => void;
    const configureGate = new Promise<void>((_res, rej) => {
      rejectConfigure = rej;
    });
    let configureStarted = false;
    s.owner["native"] = makeMockAdapter({
      configure: async () => {
        configureStarted = true;
        await configureGate;
      },
      cancel: () => {
        rejectConfigure(new Error("native runtime disconnected"));
      },
    });
    const started = object(
      await s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "cancel during configure" }],
      }),
    );
    await waitFor(() => configureStarted);
    await s.owner.request("turn/interrupt", {
      threadId: s.threadId,
      turnId: string(object(started.turn).id),
    });
    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    const state = object(parse(readFileSync(join(s.dir, "state.json"), "utf8")));
    expect(state.last_turn_status).toBe("interrupted");
    expect(state.last_error).toBeUndefined();
    const completed = notices.find((n) => n.method === "turn/completed");
    expect(object(completed?.params.turn)).toMatchObject({
      status: "interrupted",
      error: null,
    });
  } finally {
    try {
      process.kill(-adapter1.rpc.child.pid, "SIGKILL");
    } catch {
      /* already exited */
    }
    adapter1.close();
    adapter2.close();
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("P2 #13 & P3: real socket attach() returns sanitized distinct error codes/messages, rejects after close(), and DSH abort exits promptly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-p2-errors-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });

  const s = setupManagedSession(harnessDir, "p213", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });
  let connectBehavior: "auth" | "timeout" = "auth";
  s.owner["connect"] = async () => {
    if (connectBehavior === "timeout") throw new RpcTimeoutError();
    throw new Error("internal /home/secret/token auth failed");
  };

  let server: Server | undefined;
  let client: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    const sockPath = join(s.dir, "owner.sock");
    server = await startSocketServer(s.owner, sockPath);
    client = await connectRawRpc(sockPath);

    // 1. Connect/init failure -> -32000 with sanitized initFailureMessage (no raw internal path/secret).
    const authErr = await client.call("model/list", {});
    expect(object(authErr.error)).toEqual({
      code: -32000,
      message: "Antigravity failed to initialize; inspect login/network and retry",
    });

    // 2. RpcTimeoutError -> -32000 with sanitized timeout message.
    connectBehavior = "timeout";
    const timeoutErr = await client.call("config/read", {});
    expect(object(timeoutErr.error)).toEqual({
      code: -32000,
      message: "harness request timed out; delivery may have occurred",
    });

    // 3. Invalid params/state -> -32602 with safe specific message.
    const mismatchErr = await client.call("thread/resume", { threadId: "wrong-thread" });
    expect(object(mismatchErr.error)).toEqual({
      code: -32602,
      message: "harness thread mismatch",
    });

    // 4. Unsupported operation -> -32601 even WITHOUT threadId (method checked before threadId!).
    const unsupErr = await client.call("nonexistent/method", {});
    expect(object(unsupErr.error)).toEqual({
      code: -32601,
      message: "unsupported harness operation",
    });

    // 5. Raw unexpected error with sensitive internals -> -32602 scrubbed to generic message.
    s.owner["native"] = makeMockAdapter({
      skills: async () => {
        throw new Error("sensitive /etc/shadow token leaked");
      },
      rateLimits: async () => {
        throw new Error("Antigravity quota read timed out");
      },
    });
    const scrubbedErr = await client.call("skills/list", { cwds: [root] });
    expect(object(scrubbedErr.error)).toEqual({
      code: -32602,
      message: "harness request rejected",
    });

    // 5b. Antigravity quota timeout & abort errors map cleanly to -32000 (never flattened to -32602).
    const quotaTimeoutErr = await client.call("account/rateLimits/read", {});
    expect(object(quotaTimeoutErr.error)).toEqual({
      code: -32000,
      message: "Antigravity quota read timed out",
    });
    s.owner["native"] = makeMockAdapter({
      rateLimits: async () => {
        throw new Error("Antigravity quota read aborted");
      },
    });
    const quotaAbortErr = await client.call("account/rateLimits/read", {});
    expect(object(quotaAbortErr.error)).toEqual({
      code: -32000,
      message: "harness owner closed",
    });

    // 6. P3: requests after close() reject immediately with "harness owner closed" without writing history.
    s.owner.close();
    await expect(s.owner.request("account/read", {})).rejects.toThrow("harness owner closed");
    await expect(s.owner.request("model/list", {})).rejects.toThrow("harness owner closed");
    await expect(
      s.owner.request("turn/start", {
        threadId: s.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "must not write history" }],
      }),
    ).rejects.toThrow("harness owner closed");
    expect(existsSync(join(s.dir, "history.jsonl"))).toBe(false);

    // 7. P3: DSH startup poll exits promptly when aborted via signal (checks rpc.alive(), not just exitCode).
    const abortController = new AbortController();
    const tDsh = performance.now();
    const dshConnect = connectNative(
      "dsh",
      {
        command: [process.execPath, "-e", "setInterval(() => {}, 1000);"],
        cwd: root,
        model: "deepseek-v4-flash",
        route: "fixture",
        event: () => {},
        permission: () => {},
        persist: () => {},
      },
      async () => {},
      abortController.signal,
    );
    setTimeout(() => abortController.abort(), 60);
    await expect(dshConnect).rejects.toThrow();
    expect(performance.now() - tDsh).toBeLessThan(1500);
  } finally {
    client?.close();
    server?.close();
    s.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 3 P1-1: cancelled/failed configure() never silently re-enables Turbo on omitted-settings Turn 3", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r3-p1-1-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const owners: Owner[] = [];

  try {
    // --- Case A: Turn 2 switches live adapter to default then fails during mode switch (adapter stays alive) ---
    const sAlive = setupManagedSession(harnessDir, "p11a", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sAlive.owner);
    let turboA = true;
    let modeA = "default";
    const configuredCallsA: Record<string, string>[] = [];
    const adapterA: NativeAdapter = {
      ...makeMockAdapter(),
      get settings() {
        return [makeModeSetting(modeA), antigravityToolPermissionSetting(turboA)];
      },
      configure: async (values) => {
        configuredCallsA.push({ ...values });
        if (values.tool_permission !== undefined) turboA = values.tool_permission === "turbo";
        if (values.mode === "plan") {
          throw new Error("mode switch failed after permission restart");
        }
        if (values.mode !== undefined) modeA = values.mode;
      },
      run: async () => `ran turbo=${turboA}`,
    };
    sAlive.owner["native"] = adapterA;

    // Turn 1: explicit turbo succeeds.
    await sAlive.owner.request("turn/start", {
      threadId: sAlive.threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "turbo", mode: "default" },
      input: [{ type: "text", text: "turn 1" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sAlive.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(turboA).toBe(true);

    // Turn 2: switches to default + mode=plan -> permission restart applies default, then mode=plan fails.
    await sAlive.owner.request("turn/start", {
      threadId: sAlive.threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "default", mode: "plan" },
      input: [{ type: "text", text: "turn 2" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sAlive.dir, "state.json"), "utf8"))).status === "failed",
    );
    expect(turboA).toBe(false);

    // Turn 3: omits model and sessionSettings -> MUST stay turbo=false!
    await sAlive.owner.request("turn/start", {
      threadId: sAlive.threadId,
      input: [{ type: "text", text: "turn 3" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sAlive.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(turboA).toBe(false);
    expect(configuredCallsA[2]?.tool_permission).not.toBe("turbo");

    // --- Case B: Turn 2 switches native.json to default then gets cancelled during mode switch (adapter closes & reconnects) ---
    const sDead = setupManagedSession(harnessDir, "p11b", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sDead.owner);
    let persistedTurbo = true;
    let currentAlive = true;
    let turn3Turbo = true;
    let rejectMode!: (err: Error) => void;
    const modeGate = new Promise<void>((_res, rej) => {
      rejectMode = rej;
    });
    let modeStarted = false;
    const makeStatefulAdapter = (initialTurbo: boolean): NativeAdapter => {
      let localTurbo = initialTurbo;
      return {
        ...makeMockAdapter(),
        alive: () => currentAlive,
        get settings() {
          return [makeModeSetting("default"), antigravityToolPermissionSetting(localTurbo)];
        },
        configure: async (values) => {
          if (values.tool_permission !== undefined) {
            localTurbo = values.tool_permission === "turbo";
            persistedTurbo = localTurbo;
          }
          if (values.mode === "plan") {
            modeStarted = true;
            await modeGate;
          }
        },
        cancel: () => {
          currentAlive = false;
          rejectMode(new TurnCancelled());
        },
        run: async () => {
          turn3Turbo = localTurbo;
          return `ran turbo=${localTurbo}`;
        },
      };
    };
    sDead.owner["native"] = makeStatefulAdapter(true);
    sDead.owner["connect"] = async () => {
      currentAlive = true;
      sDead.owner["native"] = makeStatefulAdapter(persistedTurbo);
    };

    // Turn 1: explicit turbo succeeds.
    await sDead.owner.request("turn/start", {
      threadId: sDead.threadId,
      model: "gemini-pro",
      effort: "low",
      sessionSettings: { tool_permission: "turbo" },
      input: [{ type: "text", text: "turn 1" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sDead.dir, "state.json"), "utf8"))).status === "done",
    );

    // Turn 2: switches persistedTurbo to false, then cancelled during mode=plan (killing adapter).
    const t2 = object(
      await sDead.owner.request("turn/start", {
        threadId: sDead.threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default", mode: "plan" },
        input: [{ type: "text", text: "turn 2" }],
      }),
    );
    await waitFor(() => modeStarted);
    await sDead.owner.request("turn/interrupt", {
      threadId: sDead.threadId,
      turnId: string(object(t2.turn).id),
    });
    await waitFor(
      () =>
        object(parse(readFileSync(join(sDead.dir, "state.json"), "utf8"))).status === "cancelled",
    );
    expect(persistedTurbo).toBe(false);

    // Turn 3: omits model and sessionSettings -> reconnects from persisted default, MUST stay turbo=false!
    await sDead.owner.request("turn/start", {
      threadId: sDead.threadId,
      input: [{ type: "text", text: "turn 3" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sDead.dir, "state.json"), "utf8"))).status === "done",
    );
    expect(persistedTurbo).toBe(false);
    expect(turn3Turbo).toBe(false);
  } finally {
    for (const o of owners) o.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 3 P1-2 & P2-1: lost native.json fails closed, legacy protocol-1 retries preserve migration, and fast-start cancelled Turn 1 stays reclaimable after empty native.json", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r3-markers-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- Case 1 (P1-2): Turn 1 completes, Turn 2 cancelled, native.json lost -> persisted:false & reopen fails closed ---
    const sLost = setupManagedSession(harnessDir, "lost1", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sLost.owner);
    const nativeId = crypto.randomUUID();
    writeFileSync(
      join(sLost.dir, "native.json"),
      JSON.stringify({ sessionId: nativeId, hasHistory: true, restorable: true }),
    );
    sLost.owner["saved"] = { sessionId: nativeId, hasHistory: true, restorable: true };
    sLost.owner["nativeCreated"] = true;
    sLost.owner["nativeDelivered"] = true;
    let blockTurn2 = false;
    let rejectTurn2!: (err: Error) => void;
    sLost.owner["native"] = makeMockAdapter({
      run: async () => {
        if (!blockTurn2) return "turn 1 done";
        await new Promise<void>((_res, rej) => {
          rejectTurn2 = rej;
        });
        return undefined;
      },
      cancel: () => rejectTurn2?.(new TurnCancelled()),
    });
    await sLost.owner.request("turn/start", {
      threadId: sLost.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "turn 1" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(sLost.dir, "state.json"), "utf8"))).status === "done",
    );
    blockTurn2 = true;
    const t2 = object(
      await sLost.owner.request("turn/start", {
        threadId: sLost.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "turn 2" }],
      }),
    );
    await waitFor(() => typeof rejectTurn2 === "function");
    await sLost.owner.request("turn/interrupt", {
      threadId: sLost.threadId,
      turnId: string(object(t2.turn).id),
    });
    await waitFor(
      () =>
        object(parse(readFileSync(join(sLost.dir, "state.json"), "utf8"))).status === "cancelled",
    );

    // Delete native.json: state.json still records native_created=true & native_delivered=true.
    rmSync(join(sLost.dir, "native.json"));
    const lostState = object(parse(readFileSync(join(sLost.dir, "state.json"), "utf8")));
    expect(lostState.native_created).toBe(true);
    expect(lostState.native_delivered).toBe(true);

    // managedLifecycleFact MUST return persisted: false.
    const lostRecord = {
      id: "lost1"
        .replace(/[^a-f0-9]/gi, "")
        .padEnd(32, "a")
        .slice(0, 32),
      provider: "antigravity" as const,
      title: "lost",
      cwd: root,
      pane_id: `kite-harness-${sLost.threadId}`,
      archived: true,
      reference: {
        source: "kite:harness",
        agent: "antigravity",
        kind: "id" as const,
        value: sLost.threadId,
      },
    };
    const lostDirByThread = join(harnessDir, sLost.threadId);
    mkdirSync(lostDirByThread, { recursive: true });
    writeFileSync(
      join(lostDirByThread, "session.json"),
      readFileSync(join(sLost.dir, "session.json")),
    );
    writeFileSync(join(lostDirByThread, "state.json"), readFileSync(join(sLost.dir, "state.json")));
    writeFileSync(
      join(lostDirByThread, "history.jsonl"),
      readFileSync(join(sLost.dir, "history.jsonl")),
    );
    expect((await managedLifecycleFact(lostRecord)).persisted).toBe(false);

    // Reopen MUST fail closed instead of silently calling session/new!
    sLost.owner.close();
    const reopenedLost = new Owner(sLost.dir);
    owners.push(reopenedLost);
    let spawnedFreshSession = false;
    reopenedLost["connect"] = async () => {
      spawnedFreshSession = true;
    };
    await expect(reopenedLost.initialize()).rejects.toThrow(
      "saved native session context is missing",
    );
    expect(spawnedFreshSession).toBe(false);

    // --- Case 2 (P2-1): Legacy protocol-1 fails login on first initialize, retry still delivers migrationContext ---
    const legDir = join(harnessDir, "legretry");
    mkdirSync(legDir, { recursive: true });
    const legThread = crypto.randomUUID();
    writeFileSync(
      join(legDir, "session.json"),
      JSON.stringify({
        id: "2".repeat(32),
        thread: legThread,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: [process.execPath, FIXTURE_PATH],
      }),
    );
    writeFileSync(
      join(legDir, "state.json"),
      JSON.stringify({ protocol: 1, status: "done", revision: 1, pid: 1, start_ticks: "1" }),
    );
    writeFileSync(
      join(legDir, "history.jsonl"),
      `${JSON.stringify({
        id: "old-msg",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "text", text: "legacy prior turn" }],
        },
      })}\n`,
    );

    const firstAttempt = new Owner(legDir);
    owners.push(firstAttempt);
    firstAttempt["connect"] = async () => {
      throw new RpcError(-32000);
    };
    await expect(firstAttempt.initialize()).rejects.toThrow();
    // state.json now has protocol: 2 WITH legacy_migration_pending: true!
    const failedLegState = object(parse(readFileSync(join(legDir, "state.json"), "utf8")));
    expect(failedLegState.protocol).toBe(2);
    expect(failedLegState.legacy_migration_pending).toBe(true);
    firstAttempt.close();

    // Retry after login succeeds: idle initialize() persists empty native.json (hasHistory: false) and closes before Turn 1.
    const idleInitOwner = new Owner(legDir);
    owners.push(idleInitOwner);
    expect(idleInitOwner["migration"]).toContain("legacy prior turn");
    idleInitOwner["connect"] = async () => {
      const emptySaved = {
        sessionId: crypto.randomUUID(),
        hasHistory: false,
        restorable: false,
        toolPermission: "turbo",
      };
      writeFileSync(join(legDir, "native.json"), JSON.stringify(emptySaved));
      idleInitOwner["saved"] = emptySaved;
      idleInitOwner["nativeCreated"] = true;
      idleInitOwner["native"] = makeMockAdapter();
    };
    await idleInitOwner.initialize();
    const idleLegState = object(parse(readFileSync(join(legDir, "state.json"), "utf8")));
    expect(idleLegState.native_created).toBe(true);
    expect(idleLegState.native_delivered).toBe(false);
    expect(idleLegState.legacy_migration_pending).toBe(true);
    idleInitOwner.close();

    // Reopen after idle initialize(): migration MUST STILL be loaded (even though native.json exists with hasHistory: false)
    // and delivered once on Turn 1, then cleared!
    const retryOwner = new Owner(legDir);
    owners.push(retryOwner);
    expect(retryOwner["migration"]).toContain("legacy prior turn");
    let deliveredBlocks: NativeBlock[] = [];
    retryOwner["connect"] = async () => {
      retryOwner["native"] = makeMockAdapter({
        run: async (blocks) => {
          deliveredBlocks = blocks;
          return "migrated ok";
        },
      });
    };
    await retryOwner.initialize();
    await retryOwner.request("turn/start", {
      threadId: legThread,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "continue legacy" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(legDir, "state.json"), "utf8"))).status === "done",
    );
    expect(JSON.stringify(deliveredBlocks)).toContain("Earlier public conversation");
    expect(JSON.stringify(deliveredBlocks)).toContain("legacy prior turn");
    const afterMigState = object(parse(readFileSync(join(legDir, "state.json"), "utf8")));
    expect(afterMigState.legacy_migration_pending).toBeUndefined();
    expect(afterMigState.native_delivered).toBe(true);

    // --- Case 3: Fast-start cancelled Turn 1 stays persisted:true even after background boot writes empty native.json ---
    const cmdEmpty = ["env", `HOME=${root}`, "CASE=r3empty", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmdEmpty, makeCatalogSnapshot(), process.env, root);
    const emptyThread = crypto.randomUUID();
    const emptyDir = join(harnessDir, emptyThread);
    mkdirSync(emptyDir, { recursive: true });
    writeFileSync(
      join(emptyDir, "session.json"),
      JSON.stringify({
        id: "3".repeat(32),
        thread: emptyThread,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: cmdEmpty,
      }),
    );
    const emptyOwner = new Owner(emptyDir);
    owners.push(emptyOwner);
    let releaseEmptyBoot!: () => void;
    const emptyBootGate = new Promise<void>((r) => {
      releaseEmptyBoot = r;
    });
    emptyOwner["connect"] = async () => {
      await emptyBootGate;
      const saved = {
        sessionId: crypto.randomUUID(),
        hasHistory: false,
        restorable: false,
        toolPermission: "turbo",
      };
      emptyOwner["saved"] = saved;
      emptyOwner["nativeCreated"] = true;
      writeFileSync(join(emptyDir, "native.json"), JSON.stringify(saved));
      emptyOwner["native"] = makeMockAdapter();
    };
    await emptyOwner.initialize();
    const emptyT1 = object(
      await emptyOwner.request("turn/start", {
        threadId: emptyThread,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "cancelled before boot" }],
      }),
    );
    await emptyOwner.request("turn/interrupt", {
      threadId: emptyThread,
      turnId: string(object(emptyT1.turn).id),
    });
    await waitFor(
      () =>
        object(parse(readFileSync(join(emptyDir, "state.json"), "utf8"))).status === "cancelled",
    );
    releaseEmptyBoot();
    await waitFor(() => emptyOwner["connectPromise"] === undefined);

    const emptyState = object(parse(readFileSync(join(emptyDir, "state.json"), "utf8")));
    expect(emptyState.native_created).toBe(true);
    expect(emptyState.native_delivered).toBe(false);
    const emptyFact = await managedLifecycleFact({
      id: "3".repeat(32),
      provider: "antigravity",
      title: "fast-start empty native",
      cwd: root,
      pane_id: `kite-harness-${emptyThread}`,
      archived: true,
      reference: {
        source: "kite:harness",
        agent: "antigravity",
        kind: "id",
        value: emptyThread,
      },
    });
    expect(emptyFact.idle).toBe(true);
    expect(emptyFact.persisted).toBe(true);
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 3 P2-2 & P2 #5: initialize respects owner.lock before reconnecting and startConnect waits for dying native child exit", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r3-lock-exit-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const owners: Owner[] = [];

  try {
    // --- Case A (P2-2): initialize MUST NOT spawn replacement or rewrite native.json while owner.lock is held ---
    const sLock = setupManagedSession(harnessDir, "lock1", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sLock.owner);
    sLock.owner["native"] = makeMockAdapter({ alive: () => false });
    let connectCalled = false;
    sLock.owner["connect"] = async () => {
      connectCalled = true;
      writeFileSync(join(sLock.dir, "native.json"), JSON.stringify({ rewritten: true }));
      sLock.owner["native"] = makeMockAdapter();
    };
    const releaseLock = tryLock(join(sLock.dir, "owner.lock"));
    expect(releaseLock).toBeDefined();
    const initPending = sLock.owner.request("initialize", {});
    try {
      await Bun.sleep(60);
      expect(connectCalled).toBe(false);
      expect(existsSync(join(sLock.dir, "native.json"))).toBe(false);
    } finally {
      releaseLock?.();
    }
    await initPending;
    expect(connectCalled).toBe(true);
    expect(existsSync(join(sLock.dir, "native.json"))).toBe(true);

    // --- Case B (P2 #5): startConnect waits for dying native child to exit before spawning replacement ---
    const sOverlap = setupManagedSession(harnessDir, "ovlp1", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    owners.push(sOverlap.owner);
    const readyFile = join(root, "slow-exit-ready");
    const slowExitChild = Bun.spawn(
      [
        "sh",
        "-c",
        'trap "sleep 0.15; exit 0" TERM; printf ready > "$1"; while true; do sleep 0.05; done',
        "_",
        readyFile,
      ],
      { stdout: "ignore", stderr: "ignore", detached: true },
    );
    await waitFor(() => existsSync(readyFile), 2000);
    let oldChildAliveDuringReplacement = true;
    const dyingAdapter = Object.assign(
      makeMockAdapter({
        alive: () => false,
        close: () => {
          try {
            process.kill(-slowExitChild.pid, "SIGTERM");
          } catch {
            slowExitChild.kill("SIGTERM");
          }
        },
      }),
      { child: slowExitChild },
    );
    sOverlap.owner["native"] = dyingAdapter;
    sOverlap.owner["connect"] = async () => {
      oldChildAliveDuringReplacement =
        slowExitChild.exitCode === null &&
        slowExitChild.signalCode === null &&
        Boolean(startTicks(slowExitChild.pid));
      sOverlap.owner["native"] = makeMockAdapter();
    };

    await sOverlap.owner.request("initialize", {});
    expect(oldChildAliveDuringReplacement).toBe(false);
  } finally {
    for (const o of owners) o.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 3 P2-3: 32+ slow skills/list requests on one Unix socket never starve turn/interrupt and overflow rejects with -32000", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r3-flood-"));
  const harnessDir = join(root, "harnesses");
  const projectA = join(root, "project-a");
  const projectB = join(root, "project-b");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(projectA, { recursive: true });
  mkdirSync(projectB, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const slowCmd = [
    "env",
    `HOME=${projectB}`,
    "KITE_FIXTURE_AGY_SIGNED_IN=1",
    "KITE_FIXTURE_AGY_SLOW_LOGIN=1",
    process.execPath,
    FIXTURE_PATH,
  ];
  writeAntigravityCatalogCache(
    slowCmd,
    makeCatalogSnapshot({
      skills: [{ name: "skill-a", description: "Only A", path: "/skill-a", enabled: true }],
    }),
    process.env,
    projectA,
  );
  const s = setupManagedSession(harnessDir, "fld1", { cwd: projectB, command: slowCmd });
  let server: Server | undefined;
  let client: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    await s.owner.initialize();
    const sockPath = join(s.dir, "owner.sock");
    server = await startSocketServer(s.owner, sockPath);
    client = await connectRawRpc(sockPath);

    await client.call("initialize", {});
    const started = await client.call("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "must not reach prompt under 32-read flood" }],
    });
    const turnId = string(object(object(started.result).turn).id);
    await waitFor(
      () =>
        existsSync(join(projectB, "agy-fixture-methods")) &&
        readFileSync(join(projectB, "agy-fixture-methods"), "utf8").includes("session/new"),
      2000,
    );

    // Flood 32 slow skills/list requests to fill normalInFlight to MAX_INFLIGHT_PER_SOCKET.
    const flood = Array.from({ length: 32 }, () =>
      client?.call("skills/list", { cwds: [projectB] }).catch(() => undefined),
    );
    // 33rd normal request MUST be rejected immediately with -32000 instead of stalling the reader.
    const overflowPromise = client.call("skills/list", { cwds: [projectB] });

    // Control RPCs (thread/turns/list + turn/interrupt) MUST execute immediately despite 32 in-flight reads!
    const t0 = performance.now();
    const turnsPromise = client.call("thread/turns/list", { threadId: s.threadId });
    const interruptPromise = client.call("turn/interrupt", { threadId: s.threadId, turnId });

    const [overflowReply, turnsReply, interruptReply] = await Promise.all([
      overflowPromise,
      turnsPromise,
      interruptPromise,
    ]);
    const elapsedMs = performance.now() - t0;

    expect(object(overflowReply.error)).toEqual({
      code: -32000,
      message: "too many concurrent harness requests",
    });
    expect(turnsReply.error).toBeUndefined();
    expect(interruptReply.error).toBeUndefined();
    expect(elapsedMs).toBeLessThan(1000);

    await waitFor(
      () => object(parse(readFileSync(join(s.dir, "state.json"), "utf8"))).status === "cancelled",
      1500,
    );
    expect(existsSync(join(projectB, "agy-fixture-prompts"))).toBe(false);

    client.close();
    await Promise.all(flood);
  } finally {
    client?.close();
    server?.close();
    s.owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 3 P2-6: new socket initialize succeeds during AcpAdapter.restart() and Owner.close() aborts restart without spawning or writing native.json", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r3-p2-6-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });

  class RestartingStubAcp extends AcpAdapter {
    constructor(
      command: string[],
      private readonly nextCommand: string[],
      persist: (v: import("@kite/protocol").Json) => void,
    ) {
      super(
        {
          command,
          cwd: root,
          model: "",
          route: "",
          event: () => {},
          permission: () => {},
          persist,
        },
        null,
      );
      this.models = [makeModel("gemini-pro", ["low"])];
      this.currentModel = "gemini-pro";
      this.currentEffort = "low";
    }
    override async configure(): Promise<void> {
      await this.restart(this.nextCommand);
      this.options.persist({
        sessionId: crypto.randomUUID(),
        hasHistory: false,
        restorable: false,
      });
    }
    async run(): Promise<undefined> {
      return undefined;
    }
  }

  const readyA = join(root, "ready-a");
  const readyB = join(root, "ready-b");
  const spawnedAfterClose = join(root, "spawned-after-close");
  const stubborn = (readyFile: string) => [
    "sh",
    "-c",
    'trap "" TERM; printf ready > "$1"; sleep 30',
    "_",
    readyFile,
  ];
  const markerCmd = ["sh", "-c", 'printf spawned > "$1"; sleep 30', "_", spawnedAfterClose];

  const s1 = setupManagedSession(harnessDir, "p26a", { cwd: root, command: stubborn(readyA) });
  const s2 = setupManagedSession(harnessDir, "p26b", { cwd: root, command: stubborn(readyB) });
  const adapter1 = new RestartingStubAcp(stubborn(readyA), ["sh", "-c", "sleep 30"], () => {});
  const adapter2 = new RestartingStubAcp(stubborn(readyB), markerCmd, (v) => {
    if (s2.owner["closeController"].signal.aborted) return;
    writeFileSync(join(s2.dir, "native.json"), JSON.stringify(v));
  });
  s1.owner["native"] = adapter1;
  s2.owner["native"] = adapter2;

  let server: Server | undefined;
  let newClient: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    await waitFor(() => existsSync(readyA) && existsSync(readyB), 2000);

    // Part (a): During active restart() exit wait, new-socket initialize succeeds & turn/interrupt cancels promptly!
    const t1 = object(
      await s1.owner.request("turn/start", {
        threadId: s1.threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "restart in flight" }],
      }),
    );
    const turnId = string(object(t1.turn).id);
    await waitFor(() => adapter1.isRestarting() && !adapter1.alive(), 2000);
    expect(s1.owner["connectPromise"]).toBeUndefined();

    const sockPath = join(s1.dir, "owner.sock");
    server = await startSocketServer(s1.owner, sockPath);
    newClient = await connectRawRpc(sockPath);

    const t0 = performance.now();
    const initReply = await newClient.call("initialize", {});
    expect(initReply.error).toBeUndefined();
    expect(object(object(initReply.result).serverInfo).name).toBe("kite-harness");

    const intReply = await newClient.call("turn/interrupt", { threadId: s1.threadId, turnId });
    expect(intReply.error).toBeUndefined();
    expect(performance.now() - t0).toBeLessThan(1000);
    await waitFor(
      () => object(parse(readFileSync(join(s1.dir, "state.json"), "utf8"))).status === "cancelled",
    );

    // Part (b): Owner.close() during restart() exit wait aborts immediately without spawning replacement or writing native.json!
    await s2.owner.request("turn/start", {
      threadId: s2.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "close during restart" }],
    });
    await waitFor(() => adapter2.isRestarting() && !adapter2.alive(), 2000);
    s2.owner.close();
    await waitFor(() => !adapter2.isRestarting(), 1000);
    await Bun.sleep(100);
    expect(existsSync(spawnedAfterClose)).toBe(false);
    expect(existsSync(join(s2.dir, "native.json"))).toBe(false);
  } finally {
    for (const adapter of [adapter1, adapter2]) {
      try {
        process.kill(-adapter.rpc.child.pid, "SIGKILL");
      } catch {
        /* already exited */
      }
      adapter.close();
    }
    newClient?.close();
    server?.close();
    s1.owner.close();
    s2.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 4 P1-B & P1-C: legacy protocol-1 with turn_id+done preserves bounded legacy_migration_bytes across login failures, idle init, cancelled/queued turns, and 600 KiB failed turns", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r4-legacy-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    const legDir = join(harnessDir, "legp1bc");
    mkdirSync(legDir, { recursive: true });
    const legThread = crypto.randomUUID();
    writeFileSync(
      join(legDir, "session.json"),
      JSON.stringify({
        id: "4".repeat(32),
        thread: legThread,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: [process.execPath, FIXTURE_PATH],
      }),
    );
    // Realistic legacy protocol-1 state.json WITH turn_id AND status: "done"!
    writeFileSync(
      join(legDir, "state.json"),
      JSON.stringify({
        protocol: 1,
        status: "done",
        revision: 3,
        pid: 1,
        start_ticks: "1",
        turn_id: "legacy-completed-turn",
      }),
    );
    const initialHistory = `${JSON.stringify({
      id: "legacy-u1",
      type: "response_item",
      payload: {
        type: "message",
        role: "user",
        content: [{ type: "text", text: "LEGACY-ORIGIN-MESSAGE" }],
      },
    })}\n`;
    writeFileSync(join(legDir, "history.jsonl"), initialHistory);
    const expectedBytes = Buffer.byteLength(initialHistory);

    // 1. First open fails login: state.json records protocol=2, last_turn_status="completed",
    // native_created=false, native_delivered=false, legacy_migration_pending=true, legacy_migration_bytes=expectedBytes.
    const o1 = new Owner(legDir);
    owners.push(o1);
    o1["connect"] = async () => {
      throw new RpcError(-32000);
    };
    await expect(o1.initialize()).rejects.toThrow();
    const s1 = object(parse(readFileSync(join(legDir, "state.json"), "utf8")));
    expect(s1).toMatchObject({
      protocol: 2,
      turn_id: "legacy-completed-turn",
      last_turn_status: "completed",
      native_created: false,
      native_delivered: false,
      legacy_migration_pending: true,
      legacy_migration_bytes: expectedBytes,
    });
    o1.close();

    // 2. Reopen after login failure: MUST NOT fail closed despite last_turn_status="completed",
    // and cancelling Turn 1 ("NOT-DELIVERED-A") + queued ("DROPPED-QUEUE-B") + 600 KiB failed Turn 2 before delivery
    // MUST NOT pollute or overflow legacy_migration_bytes!
    const cmd = ["env", `HOME=${root}`, "CASE=r4leg", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmd, makeCatalogSnapshot(), process.env, root);
    writeFileSync(
      join(legDir, "session.json"),
      JSON.stringify({
        id: "4".repeat(32),
        thread: legThread,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: cmd,
      }),
    );
    const o2 = new Owner(legDir);
    owners.push(o2);
    let releaseBoot2!: () => void;
    const bootGate2 = new Promise<void>((r) => {
      releaseBoot2 = r;
    });
    o2["connect"] = async () => {
      await bootGate2;
      throw new RpcError(-32000);
    };
    await o2.initialize();
    const tCancel = object(
      await o2.request("turn/start", {
        threadId: legThread,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "NOT-DELIVERED-A" }],
      }),
    );
    await o2.request("turn/start", {
      threadId: legThread,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "DROPPED-QUEUE-B" }],
    });
    await o2.request("turn/interrupt", {
      threadId: legThread,
      turnId: string(object(tCancel.turn).id),
    });
    await waitFor(
      () => object(parse(readFileSync(join(legDir, "state.json"), "utf8"))).status === "cancelled",
    );
    releaseBoot2();
    await waitFor(() => o2["connectPromise"] === undefined);

    // Also run a 600 KiB Turn that fails during configure() before delivery!
    o2["native"] = makeMockAdapter({
      configure: async () => {
        throw new Error("configure failed before delivery");
      },
    });
    await o2.request("turn/start", {
      threadId: legThread,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "Z".repeat(600 * 1024) }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(legDir, "state.json"), "utf8"))).status === "failed",
    );
    o2.close();

    // 3. Idle initialize() writes empty native.json (hasHistory: false) and closes before Turn 1.
    const o3 = new Owner(legDir);
    owners.push(o3);
    o3["connect"] = async () => {
      const emptySaved = {
        sessionId: crypto.randomUUID(),
        hasHistory: false,
        restorable: false,
        toolPermission: "turbo",
      };
      writeFileSync(join(legDir, "native.json"), JSON.stringify(emptySaved));
      o3["saved"] = emptySaved;
      o3["nativeCreated"] = true;
      o3["native"] = makeMockAdapter();
    };
    await o3.initialize();
    o3.close();

    // 4. Final reopen: loads ONLY original legacy_migration_bytes (no NOT-DELIVERED-A, no DROPPED-QUEUE-B, no 600 KiB overflow)!
    const o4 = new Owner(legDir);
    owners.push(o4);
    let captured: NativeBlock[] = [];
    o4["connect"] = async () => {
      o4["native"] = makeMockAdapter({
        run: async (blocks) => {
          captured = blocks;
          return "final reply";
        },
      });
    };
    await o4.initialize();
    await o4.request("turn/start", {
      threadId: legThread,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "ACTUAL-FIRST-DELIVERY" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(legDir, "state.json"), "utf8"))).status === "done",
    );
    const rendered = JSON.stringify(captured);
    expect(rendered).toContain("LEGACY-ORIGIN-MESSAGE");
    expect(rendered).toContain("ACTUAL-FIRST-DELIVERY");
    expect(rendered).not.toContain("NOT-DELIVERED-A");
    expect(rendered).not.toContain("DROPPED-QUEUE-B");
    expect(rendered).not.toContain("ZZZZZZZZZZ");
    const finalState = object(parse(readFileSync(join(legDir, "state.json"), "utf8")));
    expect(finalState.legacy_migration_pending).toBeUndefined();
    expect(finalState.legacy_migration_bytes).toBeUndefined();
    expect(finalState.native_delivered).toBe(true);
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 4 P2-C & P2-D: model/list, config/read, skills/list respect owner.lock on reconnect and connectNative waits for failing slow-exit child before rejecting", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r4-lock-exit-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  const owners: Owner[] = [];

  try {
    // --- P2-C: Holding owner.lock blocks initialize + skills/list + model/list + config/read reconnects ---
    const cmd = ["env", `HOME=${root}`, "CASE=r4p2c", process.execPath, FIXTURE_PATH];
    writeAntigravityCatalogCache(cmd, makeCatalogSnapshot(), process.env, root);
    const s = setupManagedSession(harnessDir, "p2c1", { cwd: root, command: cmd });
    owners.push(s.owner);

    let connects = 0;
    s.owner["connect"] = async () => {
      connects++;
      if (connects === 1) throw new RpcError(-32000);
      writeFileSync(join(s.dir, "native.json"), JSON.stringify({ rewritten: true }));
      s.owner["native"] = makeMockAdapter({
        skills: async (cwds) => ({
          data: cwds.map((cwd) => ({ cwd, skills: [], errors: [] })),
        }),
      });
    };
    await s.owner.initialize();
    await waitFor(
      () => s.owner["connectPromise"] === undefined && s.owner["warmCatalog"] === undefined,
    );
    expect(connects).toBe(1);

    const releaseLock = tryLock(join(s.dir, "owner.lock"));
    expect(releaseLock).toBeDefined();
    const pendingAll = Promise.all([
      s.owner.request("skills/list", { cwds: [root] }),
      s.owner.request("model/list", {}),
      s.owner.request("config/read", {}),
      s.owner.request("initialize", {}),
    ]);
    try {
      await Bun.sleep(80);
      expect(connects).toBe(1);
      expect(existsSync(join(s.dir, "native.json"))).toBe(false);
    } finally {
      releaseLock?.();
    }
    await pendingAll;
    expect(connects).toBe(2);
    expect(existsSync(join(s.dir, "native.json"))).toBe(true);

    // --- P2-D: connectNative waits for failing slow-exit subprocess to exit before rejecting ---
    const pidFile = join(root, "slow-fail-pid");
    const slowFailScript = join(root, "slow-fail.ts");
    writeFileSync(
      slowFailScript,
      `import { writeFileSync } from "node:fs";
writeFileSync(${JSON.stringify(pidFile)}, String(process.pid));
process.on("SIGTERM", () => {
  setTimeout(() => process.exit(0), 180);
});
for await (const chunk of Bun.stdin.stream()) {
  const text = Buffer.from(chunk).toString();
  for (const line of text.split("\\n")) {
    if (!line.trim()) continue;
    const msg = JSON.parse(line);
    if (msg.method === "initialize") {
      process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "auth failed" } }) + "\\n");
    }
  }
}
`,
    );
    await expect(
      connectNative(
        "antigravity",
        {
          command: [process.execPath, slowFailScript],
          cwd: root,
          model: "",
          route: "",
          event: () => {},
          permission: () => {},
          persist: () => {},
        },
        async () => {},
      ),
    ).rejects.toThrow();
    const failedPid = Number(readFileSync(pidFile, "utf8").trim());
    expect(Number.isSafeInteger(failedPid) && failedPid > 1).toBe(true);
    // By the time connectNative rejects, the failed slow-exit subprocess MUST already be gone (no overlap!).
    expect(startTicks(failedPid)).toBeUndefined();
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 4 P2-E: failed session/set_config_option before session/prompt keeps native_delivered=false and preserves legacy migration for retry", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r4-p2e-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const promptLog = join(root, "prompts.jsonl");
  const modelRejectScript = join(root, "model-reject-fixture.ts");
  writeFileSync(
    modelRejectScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "11111111-2222-4333-8444-555555555555";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let failOnce = true;
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }, { value: "gemini-flash", name: "gemini-flash" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }, { modelId: "gemini-flash-low", name: "Flash (Low)" }] } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/set_config_option") {
    if (p.configId === "model" && p.value === "gemini-flash" && failOnce) {
      failOnce = false;
      send({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "model switch rejected" } });
    } else {
      send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
    }
  } else if (msg.method === "session/prompt") {
    appendFileSync(${JSON.stringify(promptLog)}, JSON.stringify(p.prompt) + "\\n");
    send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "delivered ok" } } } });
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`,
  );

  const dir = join(harnessDir, "p2e1");
  mkdirSync(dir, { recursive: true });
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "5".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "",
      command: [process.execPath, modelRejectScript],
    }),
  );
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({ protocol: 1, status: "done", revision: 1, pid: 1, start_ticks: "1" }),
  );
  writeFileSync(
    join(dir, "history.jsonl"),
    `${JSON.stringify({
      id: "old-1",
      type: "response_item",
      payload: {
        type: "message",
        role: "user",
        content: [{ type: "text", text: "LEGACY-BEFORE-MODEL-SELECT-FAIL" }],
      },
    })}\n`,
  );

  const owner = new Owner(dir);
  try {
    await owner.initialize();

    // Turn 1 fails inside Antigravity.run() -> select("model", "gemini-flash") BEFORE session/prompt!
    await owner.request("turn/start", {
      threadId,
      model: "gemini-flash",
      effort: "low",
      input: [{ type: "text", text: "first attempt rejected at model select" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "failed",
    );
    expect(existsSync(promptLog)).toBe(false);
    const failedState = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(failedState.native_delivered).toBe(false);
    expect(failedState.legacy_migration_pending).toBe(true);

    // Turn 2 succeeds and MUST still deliver LEGACY-BEFORE-MODEL-SELECT-FAIL!
    await owner.request("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "second attempt succeeds" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "done",
    );
    const prompts = readFileSync(promptLog, "utf8");
    expect(prompts).toContain("Earlier public conversation");
    expect(prompts).toContain("LEGACY-BEFORE-MODEL-SELECT-FAIL");
    expect(prompts).toContain("second attempt succeeds");
    const doneState = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(doneState.native_delivered).toBe(true);
    expect(doneState.legacy_migration_pending).toBeUndefined();
  } finally {
    owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P2-2: initialize waiting on owner.lock never blocks turn/interrupt, approval response(), or thread/turns/list while per-socket caps stay bounded", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p2-2-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });

  // --- Sub-case A: External owner.lock held + initialize waiting + 512 thread/turns/list burst + turn/interrupt + second socket ---
  const s = setupManagedSession(harnessDir, "p22a", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });
  let cancelCalled = false;
  let finishRun: (() => void) | undefined;
  s.owner["native"] = makeMockAdapter({
    run: async () => {
      await new Promise<void>((resolveRun) => {
        finishRun = resolveRun;
      });
      throw new TurnCancelled();
    },
    cancel: () => {
      cancelCalled = true;
      finishRun?.();
    },
  });

  let server: Server | undefined;
  let client1: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let client2: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let releaseLock: (() => void) | undefined;
  try {
    const sockPath = join(s.dir, "owner.sock");
    server = await startSocketServer(s.owner, sockPath);
    client1 = await connectRawRpc(sockPath);
    client2 = await connectRawRpc(sockPath);

    // Start an active turn first.
    const started = await client1.call("turn/start", {
      threadId: s.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "active turn while owner.lock held" }],
    });
    expect(started.error).toBeUndefined();
    const turnId = string(object(object(started.result).turn).id);

    // Hold external owner.lock so initialize waits on it!
    releaseLock = tryLock(join(s.dir, "owner.lock"));
    expect(releaseLock).toBeDefined();
    let initSettled = false;
    const initPromise = client1.call("initialize", {});
    initPromise
      .finally(() => {
        initSettled = true;
      })
      .catch(() => undefined);
    await Bun.sleep(20);

    // Flood 512 thread/turns/list + send turn/interrupt on client1, plus thread/turns/list on client2 WHILE lock is STILL held!
    const t0 = performance.now();
    const burst = Array.from({ length: 512 }, () => {
      const p = client1?.call("thread/turns/list", { threadId: s.threadId });
      p?.catch(() => undefined);
      return p;
    });
    const secondSocketTurns = client2.call("thread/turns/list", { threadId: s.threadId });
    secondSocketTurns.catch(() => undefined);
    const interruptReply = await client1.call("turn/interrupt", {
      threadId: s.threadId,
      turnId,
    });
    const interruptMs = performance.now() - t0;
    expect(interruptReply.error).toBeUndefined();
    expect(cancelCalled).toBe(true);
    // Deterministic non-blocking proof: owner.lock is STILL held and initialize has NOT settled yet.
    expect(tryLock(join(s.dir, "owner.lock"))).toBeUndefined();
    expect(initSettled).toBe(false);
    // Keep original 200ms expectation for the lock-free control lane? Note: after queueing 512
    // synchronous writes on a shared CI runner this hit 253ms; 500ms guards regression while the
    // deterministic lock-held & initSettled checks above prove zero blocking on owner.lock.
    expect(interruptMs).toBeLessThan(500);

    const secondTurnsRes = await secondSocketTurns;
    expect(secondTurnsRes.error).toBeUndefined();
    expect(tryLock(join(s.dir, "owner.lock"))).toBeUndefined();
    expect(initSettled).toBe(false);

    // All 512 thread/turns/list MUST settle immediately WITHOUT waiting on owner.lock!
    const burstResults = await Promise.all(burst);
    for (const r of burstResults) {
      expect(r).toBeDefined();
      if (r?.error) {
        expect(object(r.error).code).toBe(-32000);
        expect(object(r.error).message).toBe("too many concurrent harness requests");
      }
    }
    expect(tryLock(join(s.dir, "owner.lock"))).toBeUndefined();
    expect(initSettled).toBe(false);

    // Overflowing the normal lane with 64 blocked initialize calls while owner.lock is held rejects excess with -32000 immediately!
    const initFlood = Array.from({ length: 64 }, () => {
      const p = client1?.call("initialize", {});
      p?.catch(() => undefined);
      return p;
    });
    const excessInit = await Promise.all(initFlood.slice(31));
    let initRejected = 0;
    for (const r of excessInit) {
      if (
        r?.error &&
        object(r.error).code === -32000 &&
        object(r.error).message === "too many concurrent harness requests"
      ) {
        initRejected++;
      }
    }
    expect(initRejected).toBe(33);

    // Release owner.lock -> original + admitted initialize requests complete cleanly.
    releaseLock?.();
    releaseLock = undefined;
    expect((await initPromise).error).toBeUndefined();
    const admittedInit = await Promise.all(initFlood.slice(0, 31));
    for (const r of admittedInit) expect(r?.error).toBeUndefined();
  } finally {
    releaseLock?.();
    client1?.close();
    client2?.close();
    server?.close();
    s.owner.close();
  }

  // --- Sub-case B: External owner.lock held + initialize waiting + pending approval -> response() completes <200ms WHILE lock held ---
  const sApp = setupManagedSession(harnessDir, "p22b", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });
  let approveReceived: { id: unknown; accepted: boolean } | undefined;
  let finishAppRun: (() => void) | undefined;
  sApp.owner["native"] = makeMockAdapter({
    run: async () => {
      await new Promise<void>((resolveRun) => {
        finishAppRun = resolveRun;
      });
      return "approved and finished";
    },
    approve: async (req, accepted) => {
      approveReceived = { id: req.id, accepted };
      finishAppRun?.();
    },
    cancel: () => {
      finishAppRun?.();
    },
  });

  let appServer: Server | undefined;
  let appClient: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let releaseAppLock: (() => void) | undefined;
  try {
    const sockPath = join(sApp.dir, "owner.sock");
    appServer = await startSocketServer(sApp.owner, sockPath);
    appClient = await connectRawRpc(sockPath);

    await appClient.call("turn/start", {
      threadId: sApp.threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "needs approval while lock held" }],
    });

    const approvalPromptPromise = appClient.waitForMessage(
      (msg) => msg.method === "item/commandExecution/requestApproval",
    );
    sApp.owner["permission"]({
      id: "perm-lock-1",
      params: {
        sessionId: "sess-1",
        toolCall: { toolCallId: "tc-1", title: "bash", rawInput: { command: "echo ok" } },
        options: [{ kind: "allow_once", optionId: "allow" }],
      },
    });
    const approvalPrompt = await approvalPromptPromise;
    const approvalReqId = string(approvalPrompt.id);

    // Hold external owner.lock so initialize waits on it!
    releaseAppLock = tryLock(join(sApp.dir, "owner.lock"));
    expect(releaseAppLock).toBeDefined();
    let appInitSettled = false;
    const initWaiting = appClient.call("initialize", {});
    initWaiting
      .finally(() => {
        appInitSettled = true;
      })
      .catch(() => undefined);
    await Bun.sleep(20);

    // Send approval response() on the SAME socket while owner.lock is STILL held!
    const t0 = performance.now();
    const resolvedPromise = appClient.waitForMessage(
      (msg) =>
        msg.method === "serverRequest/resolved" && object(msg.params).requestId === approvalReqId,
      1000,
    );
    resolvedPromise.catch(() => undefined);
    appClient.sendRaw({ id: approvalReqId, result: { decision: "accept" } });
    await resolvedPromise;
    const approveMs = performance.now() - t0;
    expect(tryLock(join(sApp.dir, "owner.lock"))).toBeUndefined();
    expect(appInitSettled).toBe(false);
    expect(approveMs).toBeLessThan(200);
    expect(approveReceived).toEqual({ id: "perm-lock-1", accepted: true });

    releaseAppLock?.();
    releaseAppLock = undefined;
    expect((await initWaiting).error).toBeUndefined();
  } finally {
    releaseAppLock?.();
    appClient?.close();
    appServer?.close();
    sApp.owner.close();
  }

  // --- Sub-case C: Direct controlRead lane cap (16) rejects overflow with -32000 when paused ---
  const sCap = setupManagedSession(harnessDir, "p22c", {
    cwd: root,
    command: [process.execPath, FIXTURE_PATH],
  });
  sCap.owner["native"] = makeMockAdapter();
  let releaseGate: (() => void) | undefined;
  const gate = new Promise<void>((resolveGate) => {
    releaseGate = resolveGate;
  });
  const origTurns = sCap.owner["turnsListRequest"].bind(sCap.owner);
  let gateCalls = 0;
  sCap.owner["turnsListRequest"] = (p: ObjectValue) => {
    if (gateCalls < 16) {
      gateCalls++;
      return gate.then(() => origTurns(p));
    }
    return origTurns(p);
  };
  let capServer: Server | undefined;
  let capClient1: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let capClient2: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    const sockPath = join(sCap.dir, "owner.sock");
    capServer = await startSocketServer(sCap.owner, sockPath);
    capClient1 = await connectRawRpc(sockPath);
    capClient2 = await connectRawRpc(sockPath);

    const calls = Array.from({ length: 64 }, () => {
      const p = capClient1?.call("thread/turns/list", { threadId: sCap.threadId });
      p?.catch(() => undefined);
      return p;
    });
    const overflow = await Promise.all(calls.slice(16));
    let rejected = 0;
    for (const r of overflow) {
      if (
        r?.error &&
        object(r.error).code === -32000 &&
        object(r.error).message === "too many concurrent harness requests"
      ) {
        rejected++;
      }
    }
    expect(rejected).toBe(48);
    // Second socket's thread/turns/list still succeeds immediately!
    const peerRes = await capClient2.call("thread/turns/list", { threadId: sCap.threadId });
    expect(peerRes.error).toBeUndefined();

    releaseGate?.();
    const admitted = await Promise.all(calls.slice(0, 16));
    for (const r of admitted) expect(r?.error).toBeUndefined();
  } finally {
    releaseGate?.();
    capClient1?.close();
    capClient2?.close();
    capServer?.close();
    sCap.owner.close();
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P1-1: v0.2.52 state.json (cancelled, no native flags) + completed Turn 1 + lost native.json reports persisted=false and fails closed without session/new", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p1-1-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const sessionNewLog = join(root, "session-new.log");
  const spyScript = join(root, "spy-fixture.ts");
  writeFileSync(
    spyScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/new") {
    appendFileSync(${JSON.stringify(sessionNewLog)}, "session/new\\n");
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "unexpected session/new" } });
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "6".repeat(32);
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: sessionId,
      thread: threadId,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "v0.2.52 upgrade session",
      command: [process.execPath, spyScript],
      model: "",
    }),
  );
  // Exact v0.2.52 history: Turn 1 completed cleanly, Turn 2 aborted.
  writeFileSync(
    join(dir, "history.jsonl"),
    `${[
      JSON.stringify({
        id: "t1:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t1", failed: false },
      }),
      JSON.stringify({
        id: "t1:user",
        type: "response_item",
        payload: { type: "message", role: "user", content: [{ type: "text", text: "turn 1" }] },
      }),
      JSON.stringify({
        id: "t1:task_complete",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "t1", failed: false },
      }),
      JSON.stringify({
        id: "t2:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t2", failed: false },
      }),
      JSON.stringify({
        id: "t2:task_aborted",
        type: "event_msg",
        payload: { type: "task_aborted", turn_id: "t2", failed: false },
      }),
    ].join("\n")}\n`,
  );
  // Exact v0.2.52 state.json: protocol 2, status "cancelled", NO native_created / native_delivered.
  const v0252State = {
    protocol: 2,
    status: "cancelled",
    revision: 4,
    pid: process.pid,
    start_ticks: startTicks(process.pid),
    turn_id: "t2",
  };
  writeFileSync(join(dir, "state.json"), JSON.stringify(v0252State));
  // native.json is MISSING (lost)!

  const owner = new Owner(dir);
  try {
    // 1. managedLifecycleFact MUST return persisted: false!
    const fact = await managedLifecycleFact({
      id: sessionId,
      provider: "antigravity",
      title: "v0.2.52 upgrade session",
      cwd: root,
      pane_id: `kite-harness-${threadId}`,
      archived: true,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
    });
    expect(fact.persisted).toBe(false);

    // 2. recoverInterruptedHarness sees valid terminal state (recovered: false).
    const rec = await recoverInterruptedHarness(dir);
    expect(rec.recovered).toBe(false);

    // 3. Reopening Owner MUST fail closed instead of silently calling session/new or overwriting state.json!
    await expect(owner.initialize()).rejects.toThrow("saved native session context is missing");
    expect(existsSync(sessionNewLog)).toBe(false);
    expect(object(parse(readFileSync(join(dir, "state.json"), "utf8")))).toEqual(v0252State);
  } finally {
    owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P1-2: listable empty session (hasHistory=true) across idle reopens and permission-switch restart + failed model select preserves legacy migration", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p1-2-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const listableFixture = (promptLog: string, rejectFlashModel: boolean) => `
import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "22222222-3333-4444-8555-666666666666";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }, { value: "gemini-flash", name: "gemini-flash" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
const models = { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }, { modelId: "gemini-flash-low", name: "Flash (Low)" }] };
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models } });
  } else if (msg.method === "session/list") {
    // List even an idle empty session (0 prompts sent) to reproduce ACP session/list visibility.
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/set_config_option") {
    if (${JSON.stringify(rejectFlashModel)} && p.configId === "model" && p.value === "gemini-flash") {
      send({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "model unavailable on server" } });
    } else {
      send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
    }
  } else if (msg.method === "session/prompt") {
    appendFileSync(${JSON.stringify(promptLog)}, JSON.stringify(p.prompt) + "\\n");
    send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "ok" } } } });
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`;

  const owners: Owner[] = [];
  try {
    // --- Repro A: Legacy protocol-1 -> init -> idle reopen #1 (hasHistory=true via session/list) -> idle reopen #2 -> Turn 1 STILL delivers migrationContext ---
    const promptLogA = join(root, "prompts-a.jsonl");
    const scriptA = join(root, "fixture-a.ts");
    writeFileSync(scriptA, listableFixture(promptLogA, false));
    const dirA = join(harnessDir, crypto.randomUUID());
    mkdirSync(dirA, { recursive: true });
    const threadA = crypto.randomUUID();
    writeFileSync(
      join(dirA, "session.json"),
      JSON.stringify({
        id: "7".repeat(32),
        thread: threadA,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: [process.execPath, scriptA],
      }),
    );
    writeFileSync(
      join(dirA, "state.json"),
      JSON.stringify({ protocol: 1, status: "done", revision: 1, pid: 1, start_ticks: "1" }),
    );
    writeFileSync(
      join(dirA, "history.jsonl"),
      `${JSON.stringify({
        id: "leg-a-1",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "text", text: "LEGACY-P1-2-IDLE-REOPEN" }],
        },
      })}\n`,
    );

    const a1 = new Owner(dirA);
    owners.push(a1);
    await a1.initialize();
    await a1.shutdown();

    // Idle reopen #1: session/list lists empty session -> native.json hasHistory becomes true!
    const a2 = new Owner(dirA);
    owners.push(a2);
    await a2.initialize();
    await a2.shutdown();
    expect(object(parse(readFileSync(join(dirA, "native.json"), "utf8"))).hasHistory).toBe(true);
    const stateAfterReopen1 = object(parse(readFileSync(join(dirA, "state.json"), "utf8")));
    expect(stateAfterReopen1.native_delivered).toBe(false);
    expect(stateAfterReopen1.legacy_migration_pending).toBe(true);

    // Idle reopen #2: MUST STILL preserve migrationContext and deliver it on Turn 1!
    const a3 = new Owner(dirA);
    owners.push(a3);
    await a3.initialize();
    const stateAfterReopen2 = object(parse(readFileSync(join(dirA, "state.json"), "utf8")));
    expect(stateAfterReopen2.native_delivered).toBe(false);
    expect(stateAfterReopen2.legacy_migration_pending).toBe(true);

    await a3.request("turn/start", {
      threadId: threadA,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "first prompt after two idle reopens" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(dirA, "state.json"), "utf8"))).status === "done",
    );
    const promptsA = readFileSync(promptLogA, "utf8");
    expect(promptsA).toContain("Earlier public conversation");
    expect(promptsA).toContain("LEGACY-P1-2-IDLE-REOPEN");
    expect(promptsA).toContain("first prompt after two idle reopens");
    const doneA = object(parse(readFileSync(join(dirA, "state.json"), "utf8")));
    expect(doneA.native_delivered).toBe(true);
    expect(doneA.legacy_migration_pending).toBeUndefined();
    await a3.shutdown();

    // --- Repro B: Permission-switch restart (sets hasHistory=true) + rejected select("model") before session/prompt -> reopen retry delivers migrationContext ---
    const promptLogB = join(root, "prompts-b.jsonl");
    const scriptB = join(root, "fixture-b.ts");
    writeFileSync(scriptB, listableFixture(promptLogB, true));
    const dirB = join(harnessDir, crypto.randomUUID());
    mkdirSync(dirB, { recursive: true });
    const threadB = crypto.randomUUID();
    writeFileSync(
      join(dirB, "session.json"),
      JSON.stringify({
        id: "8".repeat(32),
        thread: threadB,
        provider: "antigravity",
        cwd: root,
        model: "",
        command: [process.execPath, scriptB],
      }),
    );
    writeFileSync(
      join(dirB, "state.json"),
      JSON.stringify({ protocol: 1, status: "done", revision: 1, pid: 1, start_ticks: "1" }),
    );
    writeFileSync(
      join(dirB, "history.jsonl"),
      `${JSON.stringify({
        id: "leg-b-1",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "text", text: "LEGACY-P1-2-PERM-RESTART" }],
        },
      })}\n`,
    );

    const b1 = new Owner(dirB);
    owners.push(b1);
    await b1.initialize();
    // Switch tool_permission turbo -> default (restarts Antigravity, session/list sets hasHistory=true) + select("model", "gemini-flash") rejects!
    await b1.request("turn/start", {
      threadId: threadB,
      model: "gemini-flash",
      effort: "low",
      sessionSettings: { tool_permission: "default" },
      input: [{ type: "text", text: "failed turn after permission switch" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(dirB, "state.json"), "utf8"))).status === "failed",
    );
    expect(existsSync(promptLogB)).toBe(false);
    const nativeAfterPermFail = object(parse(readFileSync(join(dirB, "native.json"), "utf8")));
    expect(nativeAfterPermFail.hasHistory).toBe(true);
    expect(nativeAfterPermFail.toolPermission).toBe("default");
    const stateAfterPermFail = object(parse(readFileSync(join(dirB, "state.json"), "utf8")));
    expect(stateAfterPermFail.native_delivered).toBe(false);
    expect(stateAfterPermFail.legacy_migration_pending).toBe(true);
    await b1.shutdown();

    // Cold reopen with valid model MUST STILL deliver LEGACY-P1-2-PERM-RESTART (and NOT the failed Turn 1 prompt)!
    const b2 = new Owner(dirB);
    owners.push(b2);
    await b2.initialize();
    await b2.request("turn/start", {
      threadId: threadB,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "valid model retry after reopen" }],
    });
    await waitFor(
      () => object(parse(readFileSync(join(dirB, "state.json"), "utf8"))).status === "done",
    );
    const promptsB = readFileSync(promptLogB, "utf8");
    expect(promptsB).toContain("Earlier public conversation");
    expect(promptsB).toContain("LEGACY-P1-2-PERM-RESTART");
    expect(promptsB).not.toContain("failed turn after permission switch");
    expect(promptsB).toContain("valid model retry after reopen");
    const doneB = object(parse(readFileSync(join(dirB, "state.json"), "utf8")));
    expect(doneB.native_delivered).toBe(true);
    expect(doneB.legacy_migration_pending).toBeUndefined();
    await b2.shutdown();
  } finally {
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P2-3: Owner pins resolved_cwd across symlink repoint + adapter death, cold restart, and fails closed when pinned directory is deleted", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p2-3-"));
  const harnessDir = join(root, "harnesses");
  const projA = join(root, "projA");
  const projB = join(root, "projB");
  const link = join(root, "active-project");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, link);
  const realProjA = realpathSync(projA);
  const realProjB = realpathSync(projB);

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const cwdLog = join(root, "cwd-events.jsonl");
  const cwdScript = join(root, "cwd-fixture.ts");
  writeFileSync(
    cwdScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "33333333-4444-4555-8666-777777777777";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: "initialize", procCwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: "session/list", cwd: p.cwd, procCwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: msg.method, cwd: p.cwd, procCwd: process.cwd(), sessionId: p.sessionId ?? sid }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
  );

  const dir = join(harnessDir, crypto.randomUUID());
  mkdirSync(dir, { recursive: true });
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "9".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: link,
      model: "",
      command: [process.execPath, cwdScript],
    }),
  );

  const readLog = () =>
    readFileSync(cwdLog, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => object(parse(line)));

  const owners: Owner[] = [];
  let server1: Server | undefined;
  let client1: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let server2: Server | undefined;
  let client2: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    // (a) Initial boot pins resolved_cwd = projA; repoint link -> projB + kill native -> reconnect on same Owner stays pinned to projA!
    const owner1 = new Owner(dir);
    owners.push(owner1);
    await owner1.initialize();
    expect(object(parse(readFileSync(join(dir, "state.json"), "utf8"))).resolved_cwd).toBe(
      realProjA,
    );

    unlinkSync(link);
    symlinkSync(projB, link);
    expect(realpathSync(link)).toBe(realProjB);

    const native1 = owner1["native"];
    expect(native1).toBeDefined();
    native1?.close();
    await waitFor(() => !native1?.alive());

    const sock1 = join(dir, "owner1.sock");
    server1 = await startSocketServer(owner1, sock1);
    client1 = await connectRawRpc(sock1);
    const reinit = await client1.call("initialize", {});
    expect(reinit.error).toBeUndefined();
    const eventsAfterReconnect = readLog();
    expect(eventsAfterReconnect.some((e) => e.method === "session/resume")).toBe(true);
    for (const ev of eventsAfterReconnect) {
      expect(ev.procCwd).toBe(realProjA);
      if (ev.cwd !== undefined) expect(ev.cwd).toBe(realProjA);
    }
    client1.close();
    client1 = undefined;
    server1.close();
    server1 = undefined;
    await owner1.shutdown();

    // (b) Cold Owner close + reopen while link -> projB STILL stays pinned to projA via state.json.resolved_cwd!
    const countBeforeCold = readLog().length;
    const owner2 = new Owner(dir);
    owners.push(owner2);
    await owner2.initialize();
    const eventsAfterCold = readLog();
    expect(eventsAfterCold.length).toBeGreaterThan(countBeforeCold);
    for (const ev of eventsAfterCold) {
      expect(ev.procCwd).toBe(realProjA);
      if (ev.cwd !== undefined) expect(ev.cwd).toBe(realProjA);
    }

    // (c) Delete projA while link -> projB: BOTH same-Owner reconnect AND cold reopen MUST fail closed without spawning in projB!
    const countBeforeDelete = eventsAfterCold.length;
    rmSync(projA, { recursive: true, force: true });

    const native2 = owner2["native"];
    native2?.close();
    await waitFor(() => !native2?.alive());

    const sock2 = join(dir, "owner2.sock");
    server2 = await startSocketServer(owner2, sock2);
    client2 = await connectRawRpc(sock2);
    const failSameOwner = await client2.call("initialize", {});
    expect(object(failSameOwner.error)).toEqual({
      code: -32000,
      message: "pinned session working directory unavailable",
    });
    expect(readLog().length).toBe(countBeforeDelete);
    client2.close();
    client2 = undefined;
    server2.close();
    server2 = undefined;
    await owner2.shutdown();

    const owner3 = new Owner(dir);
    owners.push(owner3);
    await expect(owner3.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(readLog().length).toBe(countBeforeDelete);
  } finally {
    client1?.close();
    client2?.close();
    server1?.close();
    server2?.close();
    for (const o of owners) o.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P2-4: serveOwner SIGTERM awaits slow-exit native child before exiting so rapid reopen has zero overlap, and shutdown() SIGKILLs stubborn children", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p2-4-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const eventLog = join(root, "lifecycle-events.jsonl");
  const slowExitFixture = join(root, "slow-exit-acp.ts");
  writeFileSync(
    slowExitFixture,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "44444444-5555-4666-8777-888888888888";
const log = (event: string) => appendFileSync(${JSON.stringify(eventLog)}, JSON.stringify({ event, pid: process.pid, at: Date.now() }) + "\\n");
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let exiting = false;
const sigtermDone = new Promise<void>((resolveExit) => {
  process.on("SIGTERM", () => {
    if (exiting) return;
    exiting = true;
    setTimeout(() => {
      log("exit");
      resolveExit();
      process.exit(0);
    }, 900);
  });
});
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    log("ready");
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
// Wait for SIGTERM's 900ms graceful drain even if stdin EOF arrives first under heavy CPU load.
await Promise.race([sigtermDone, Bun.sleep(5000)]);
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "a".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "",
      command: [process.execPath, slowExitFixture],
    }),
  );

  const ownerModule = resolve("packages/providers/src/owner.ts");
  const spawnOwnerProc = () =>
    Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { serveOwner } from ${JSON.stringify(ownerModule)}; await serveOwner(process.argv[1]);`,
        threadId,
      ],
      {
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
        env: {
          ...process.env,
          HOME: root,
          KITE_HARNESS_STATE_DIR: harnessDir,
          KITE_DISABLE_ANTIGRAVITY_FAST_START: "1",
        },
      },
    );

  const sockPath = join(dir, "owner.sock");
  let proc1: Bun.Subprocess | undefined;
  let proc2: Bun.Subprocess | undefined;
  let stubbornChild: Bun.Subprocess | undefined;
  try {
    // 1. Start Owner #1 and wait until both owner.sock is listening and the native child logged "ready".
    proc1 = spawnOwnerProc();
    await waitFor(
      async () =>
        existsSync(sockPath) &&
        (await listening(sockPath)) &&
        existsSync(eventLog) &&
        readFileSync(eventLog, "utf8").includes('"ready"'),
      5000,
    );

    // 2. Send SIGTERM (plus a duplicate SIGTERM 100ms later to verify re-entry guard) and wait for Owner #1 to exit.
    const stopStarted = performance.now();
    proc1.kill("SIGTERM");
    setTimeout(() => {
      try {
        proc1?.kill("SIGTERM");
      } catch {
        /* already exited */
      }
    }, 100);
    const exitCode1 = await proc1.exited;
    const stopElapsed = performance.now() - stopStarted;
    expect(exitCode1).toBe(0);
    expect(stopElapsed).toBeGreaterThanOrEqual(750);
    expect(stopElapsed).toBeLessThan(4000);
    expect(existsSync(sockPath)).toBe(false);

    // 3. Immediately reopen Owner #2 and wait until owner.sock is listening and child #2 logged "ready".
    proc2 = spawnOwnerProc();
    await waitFor(
      async () =>
        existsSync(sockPath) &&
        (await listening(sockPath)) &&
        readFileSync(eventLog, "utf8").trim().split("\n").filter(Boolean).length >= 3,
      5000,
    );

    // Verify zero overlap: [ready1, exit1, ready2] with exit1.at <= ready2.at!
    const events = readFileSync(eventLog, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => object(parse(line)));
    expect(events.map((e) => e.event)).toEqual(["ready", "exit", "ready"]);
    const ready1 = events[0];
    const exit1 = events[1];
    const ready2 = events[2];
    expect(ready1?.pid).toBe(exit1?.pid);
    expect(ready2?.pid).not.toBe(ready1?.pid);
    expect(Number(exit1?.at)).toBeLessThanOrEqual(Number(ready2?.at));

    // Stop Owner #2 cleanly too.
    proc2.kill("SIGTERM");
    expect(await proc2.exited).toBe(0);

    // 4. Verify Owner.shutdown(800) escalates to -pid SIGKILL for a stubborn child ignoring SIGTERM!
    const readyFile = join(root, "stubborn-ready");
    stubbornChild = Bun.spawn(
      ["sh", "-c", 'trap "" TERM; printf ready > "$1"; sleep 30', "_", readyFile],
      { stdin: "ignore", stdout: "ignore", stderr: "ignore", detached: true },
    );
    await waitFor(() => existsSync(readyFile), 2000);
    const sStubborn = setupManagedSession(harnessDir, "p24stubborn", {
      cwd: root,
      command: [process.execPath, FIXTURE_PATH],
    });
    const stubbornPid = stubbornChild.pid;
    const mockStubborn = {
      ...makeMockAdapter({
        close: () => {
          try {
            process.kill(-stubbornPid, "SIGTERM");
          } catch {
            /* already exited */
          }
        },
      }),
      child: stubbornChild,
    } as unknown as NativeAdapter;
    sStubborn.owner["native"] = mockStubborn;
    const tKill = performance.now();
    await sStubborn.owner.shutdown(800);
    const killElapsed = performance.now() - tKill;
    expect(killElapsed).toBeLessThan(1500);
    expect(startTicks(stubbornPid)).toBeUndefined();
  } finally {
    try {
      proc1?.kill("SIGKILL");
    } catch {
      /* already exited */
    }
    try {
      proc2?.kill("SIGKILL");
    } catch {
      /* already exited */
    }
    if (stubbornChild && stubbornChild.exitCode === null && stubbornChild.signalCode === null) {
      try {
        process.kill(-stubbornChild.pid, "SIGKILL");
      } catch {
        stubbornChild.kill("SIGKILL");
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 5 P2-4 edge case: serveOwner SIGTERM during cold initialize() waits for booting slow-exit native child before exiting", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r5-p2-4-cold-init-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const eventLog = join(root, "cold-init-events.jsonl");
  const coldHangFixture = join(root, "cold-init-slow-exit.ts");
  writeFileSync(
    coldHangFixture,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const log = (event: string) => appendFileSync(${JSON.stringify(eventLog)}, JSON.stringify({ event, pid: process.pid, at: Date.now() }) + "\\n");
let exiting = false;
process.on("SIGTERM", () => {
  if (exiting) return;
  exiting = true;
  setTimeout(() => {
    log("exit");
    process.exit(0);
  }, 900);
});
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    // Signal handshake entered, then stall so Owner.initialize() stays mid-connect when SIGTERM hits serveOwner().
    log("handshake-started");
    await new Promise(() => {});
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "b".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "",
      command: [process.execPath, coldHangFixture],
    }),
  );

  const ownerModule = resolve("packages/providers/src/owner.ts");
  let proc: Bun.Subprocess | undefined;
  let nativePid: number | undefined;
  try {
    proc = Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { serveOwner } from ${JSON.stringify(ownerModule)}; await serveOwner(process.argv[1]);`,
        threadId,
      ],
      {
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
        env: {
          ...process.env,
          KITE_HARNESS_STATE_DIR: harnessDir,
          KITE_DISABLE_ANTIGRAVITY_FAST_START: "1",
        },
      },
    );

    // Wait until the booting native child has entered handshake (Owner.initialize() is still inside await this.connect()).
    await waitFor(
      () => existsSync(eventLog) && readFileSync(eventLog, "utf8").includes("handshake-started"),
      5000,
    );
    const startEvent = object(parse(readFileSync(eventLog, "utf8").trim().split("\n")[0] ?? "{}"));
    nativePid = Number(startEvent.pid);
    expect(Number.isSafeInteger(nativePid) && nativePid > 1).toBe(true);
    expect(existsSync(join(dir, "owner.sock"))).toBe(false);

    // Send SIGTERM to serveOwner() mid-cold-initialize: it MUST await the 900ms child exit before exiting!
    const stopStarted = performance.now();
    proc.kill("SIGTERM");
    const exitCode = await proc.exited;
    const stopElapsed = performance.now() - stopStarted;

    expect(exitCode).toBe(0);
    expect(stopElapsed).toBeGreaterThanOrEqual(750);
    expect(stopElapsed).toBeLessThan(4000);
    expect(startTicks(nativePid)).toBeUndefined();
    const events = readFileSync(eventLog, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => object(parse(line)));
    expect(events.map((e) => e.event)).toEqual(["handshake-started", "exit"]);
    expect(events[1]?.pid).toBe(nativePid);
  } finally {
    try {
      proc?.kill("SIGKILL");
    } catch {
      /* already exited */
    }
    if (nativePid && startTicks(nativePid)) {
      try {
        process.kill(-nativePid, "SIGKILL");
      } catch {
        try {
          process.kill(nativePid, "SIGKILL");
        } catch {
          /* already exited */
        }
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 6 P1-A: pre-stop waiting append behind owner.lock is rejected with turn interrupted and never auto-starts a new turn", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r6-p1a-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const promptLog = join(root, "prompts.jsonl");
  const holdFixture = join(root, "hold-fixture.ts");
  writeFileSync(
    holdFixture,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "55555555-6666-4777-8888-999999999999";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
let heldPromptId: number | null = null;
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    const text = (p.prompt ?? []).map((b: { text?: string }) => b.text ?? "").join("\\n");
    appendFileSync(${JSON.stringify(promptLog)}, text + "\\n");
    if (text === "hold") {
      heldPromptId = msg.id;
    } else {
      send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "done:" + text } } } });
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    }
  } else if (msg.method === "session/cancel") {
    if (heldPromptId !== null) {
      const id = heldPromptId;
      heldPromptId = null;
      send({ jsonrpc: "2.0", id, result: { stopReason: "cancelled" } });
    }
  }
}
`,
  );

  const dir = join(harnessDir, crypto.randomUUID());
  mkdirSync(dir, { recursive: true });
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "c".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "",
      command: [process.execPath, holdFixture],
    }),
  );

  const owner = new Owner(dir);
  let server: Server | undefined;
  let client: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  let releaseLock: (() => void) | undefined;
  try {
    await owner.initialize();
    const sockPath = join(dir, "owner.sock");
    server = await startSocketServer(owner, sockPath);
    client = await connectRawRpc(sockPath);

    // 1. Start active "hold" turn and wait until native receives it.
    const started = await client.call("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "hold" }],
    });
    expect(started.error).toBeUndefined();
    const turn1 = string(object(object(started.result).turn).id);
    await waitFor(() => existsSync(promptLog) && readFileSync(promptLog, "utf8").includes("hold"));

    // 2. External process holds owner.lock -> send append BEFORE-STOP-WAITING-APPEND (waits on owner.lock).
    releaseLock = tryLock(join(dir, "owner.lock"));
    expect(releaseLock).toBeDefined();
    const waitingAppend = client.call("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "BEFORE-STOP-WAITING-APPEND" }],
    });
    await Bun.sleep(25);

    // 3. Send turn/interrupt on the SAME socket while owner.lock is held -> finishes promptly and cancels turn1!
    const t0 = performance.now();
    const interruptRes = await client.call("turn/interrupt", { threadId, turnId: turn1 });
    expect(interruptRes.error).toBeUndefined();
    expect(performance.now() - t0).toBeLessThan(200);
    await waitFor(
      () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "cancelled",
    );

    // 4. Release owner.lock -> waiting pre-stop append MUST be rejected with "turn interrupted", NOT start a new turn!
    releaseLock?.();
    releaseLock = undefined;
    const appendRes = await waitingAppend;
    expect(object(appendRes.error)).toEqual({
      code: -32602,
      message: "turn interrupted",
    });
    await Bun.sleep(50);
    expect(readFileSync(promptLog, "utf8").trim().split("\n")).toEqual(["hold"]);
    const cancelledState = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(cancelledState.status).toBe("cancelled");
    expect(cancelledState.turn_id).toBe(turn1);

    // 5. A genuinely new post-stop turn/start submitted AFTER cancellation STILL succeeds cleanly!
    const postStop = await client.call("turn/start", {
      threadId,
      model: "gemini-pro",
      effort: "low",
      input: [{ type: "text", text: "AFTER-STOP-NEW-TURN" }],
    });
    expect(postStop.error).toBeUndefined();
    await waitFor(
      () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "done",
    );
    expect(readFileSync(promptLog, "utf8").trim().split("\n")).toEqual([
      "hold",
      "AFTER-STOP-NEW-TURN",
    ]);
  } finally {
    releaseLock?.();
    client?.close();
    server?.close();
    await owner.shutdown();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 6 P1-B: pinned directory identity (lstatSync + realpathSync + dev/ino) fails closed when projA becomes symlink projA->projB or recreated inode", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r6-p1b-"));
  const harnessDir = join(root, "harnesses");
  const projA = join(root, "projA");
  const projABak = join(root, "projA-backup-keeps-inode");
  const projB = join(root, "projB");
  const current = join(root, "current");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, current);
  const realProjA = realpathSync(projA);
  const realProjAStat = lstatSync(realProjA, { bigint: true });

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const cwdLog = join(root, "p1b-cwd.jsonl");
  const cwdScript = join(root, "p1b-fixture.ts");
  writeFileSync(
    cwdScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "66666666-7777-4888-8999-aaaaaaaaaaaa";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: "initialize", procCwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: msg.method, cwd: p.cwd, procCwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    appendFileSync(${JSON.stringify(cwdLog)}, JSON.stringify({ method: "session/prompt", procCwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`,
  );

  const dir = join(harnessDir, crypto.randomUUID());
  mkdirSync(dir, { recursive: true });
  const threadId = crypto.randomUUID();
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "d".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: current,
      model: "",
      command: [process.execPath, cwdScript],
    }),
  );

  const countEvents = () => readFileSync(cwdLog, "utf8").trim().split("\n").filter(Boolean).length;

  const owners: Owner[] = [];
  let server: Server | undefined;
  let client: Awaited<ReturnType<typeof connectRawRpc>> | undefined;
  try {
    const owner1 = new Owner(dir);
    owners.push(owner1);
    await owner1.initialize();
    const state1 = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(state1.resolved_cwd).toBe(realProjA);
    expect(state1.resolved_cwd_dev).toBe(realProjAStat.dev.toString());
    expect(state1.resolved_cwd_ino).toBe(realProjAStat.ino.toString());

    // (a) Move projA away and replace path projA with symlink projA -> projB!
    const countBeforeSwap = countEvents();
    renameSync(projA, projABak);
    symlinkSync(projB, projA);

    // 1. Permission-switch turn MUST fail closed immediately without spawning in projB!
    await expect(
      owner1.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "permission switch after projA symlink swap" }],
      }),
    ).rejects.toThrow("pinned session working directory unavailable");
    expect(countEvents()).toBe(countBeforeSwap);

    // 2. Kill native adapter and reconnect on SAME Owner -> fails closed!
    const native1 = owner1["native"];
    native1?.close();
    await waitFor(() => !native1?.alive());
    const sock = join(dir, "owner.sock");
    server = await startSocketServer(owner1, sock);
    client = await connectRawRpc(sock);
    const reconnectSymlink = await client.call("initialize", {});
    expect(object(reconnectSymlink.error)).toEqual({
      code: -32000,
      message: "pinned session working directory unavailable",
    });
    expect(countEvents()).toBe(countBeforeSwap);

    // 3. Cold reopen -> fails closed!
    const ownerColdSymlink = new Owner(dir);
    owners.push(ownerColdSymlink);
    await expect(ownerColdSymlink.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(countEvents()).toBe(countBeforeSwap);

    // (b) Replace symlink projA with a brand-new directory at exact same path projA (new inode, since projABak holds old inode)!
    unlinkSync(projA);
    mkdirSync(projA, { recursive: true });
    const newStat = lstatSync(projA, { bigint: true });
    expect(newStat.ino).not.toBe(realProjAStat.ino);

    // 4. Same-Owner reconnect MUST fail closed on inode mismatch!
    const reconnectNewInode = await client.call("initialize", {});
    expect(object(reconnectNewInode.error)).toEqual({
      code: -32000,
      message: "pinned session working directory unavailable",
    });
    expect(countEvents()).toBe(countBeforeSwap);

    // 5. Cold reopen MUST fail closed on inode mismatch!
    const ownerColdInode = new Owner(dir);
    owners.push(ownerColdInode);
    await expect(ownerColdInode.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(countEvents()).toBe(countBeforeSwap);
  } finally {
    client?.close();
    server?.close();
    for (const o of owners) await o.shutdown();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 6 P1-C: harnessAgent, skills/list, and AcpControl synchronize verified resolved_cwd and reject writes on repointed record.cwd", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r6-p1c-"));
  const harnessDir = join(root, "harnesses");
  const acpState = join(root, "acp-state");
  const projA = join(root, "projA");
  const projB = join(root, "projB");
  const current = join(root, "current");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(acpState, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, current);
  const realProjA = realpathSync(projA);

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const skillsFixture = join(root, "skills-fixture.ts");
  writeFileSync(
    skillsFixture,
    `import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "77777777-8888-4999-8aaa-bbbbbbbbbbbb";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "available_commands_update", availableCommands: [{ name: "proj-a-skill", description: "Skill pinned to projA" }] } } });
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "e".repeat(32);
  const rawSession = {
    id: sessionId,
    thread: threadId,
    provider: "antigravity",
    route: "",
    cwd: current,
    title: "Pinned cwd ACP sync",
    command: [process.execPath, skillsFixture],
    model: "",
  };
  writeFileSync(join(dir, "session.json"), JSON.stringify(rawSession));

  const owner = new Owner(dir);
  try {
    await owner.initialize();

    // Repoint symlink current -> projB while Owner stays pinned to projA!
    unlinkSync(current);
    symlinkSync(projB, current);

    const state = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    const info = harnessInfo(rawSession);
    expect(effectiveHarnessCwd(info, state)).toBe(realProjA);
    const agent = harnessAgent(info, state);
    expect(agent.cwd).toBe(realProjA);

    // skills/list queried with harnessAgent().cwd MUST succeed and return projA's skills!
    const skillsReply = object(await owner.request("skills/list", { cwds: [string(agent.cwd)] }));
    const entries = array(skillsReply.data).map(object);
    expect(entries).toHaveLength(1);
    expect(entries[0]?.cwd).toBe(realProjA);
    expect(entries[0]?.errors).toEqual([]);
    expect(array(entries[0]?.skills).map((s) => object(s).name)).toEqual(["proj-a-skill"]);

    // AcpControl status() projects pinned projA, while workLease()/claimLegacy()/submit() REJECT diverged record.cwd!
    const record: SessionRecord = {
      id: sessionId,
      provider: "antigravity",
      title: "Pinned cwd ACP sync",
      cwd: current,
      pane_id: `kite-harness-${threadId}`,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
    };
    let backendConnectCalls = 0;
    const control = new AcpControl(
      {
        machine: "local",
        terminalPath: "",
        workspaces: [root],
        defaultProvider: "antigravity",
        stateDirectory: acpState,
        inspect: async () => ({ state: "idle" }),
        backend: async () => {
          backendConnectCalls++;
          throw new Error("should not connect on diverged cwd");
        },
      },
      {
        list: async () => [record],
        create: async () => {
          throw new Error("unused");
        },
      },
    );

    const status = object(await control.status(sessionId));
    expect(status.cwd).toBe(realProjA);
    expect(status.cwdExists).toBe(true);
    expect(status.inWorkspace).toBe(true);

    await expect(control.claimLegacy(record)).rejects.toThrow(
      "session working directory diverged from pinned harness cwd",
    );
    await expect(
      control.submit(
        { sessionId, prompt: [{ type: "text", text: "must reject diverged write" }] },
        new AbortController().signal,
      ),
    ).rejects.toThrow("session working directory diverged from pinned harness cwd");
    expect(backendConnectCalls).toBe(0);
  } finally {
    await owner.shutdown();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 6 P2-B: protocol-2 completed history + stale native_created=false/native_delivered=false + missing native.json fails closed in BOTH lifecycle and Owner", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r6-p2b-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const sessionNewLog = join(root, "p2b-session-new.log");
  const spyScript = join(root, "p2b-spy.ts");
  writeFileSync(
    spyScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/new") {
    appendFileSync(${JSON.stringify(sessionNewLog)}, "session/new\\n");
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "unexpected session/new" } });
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "f".repeat(32);
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: sessionId,
      thread: threadId,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "stale false markers with completed history",
      command: [process.execPath, spyScript],
      model: "",
    }),
  );
  writeFileSync(
    join(dir, "history.jsonl"),
    `${[
      JSON.stringify({
        id: "t1:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t1", failed: false },
      }),
      JSON.stringify({
        id: "t1:task_complete",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "t1", failed: false },
      }),
      JSON.stringify({
        id: "t2:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t2", failed: false },
      }),
      JSON.stringify({
        id: "t2:task_aborted",
        type: "event_msg",
        payload: { type: "task_aborted", turn_id: "t2", failed: false },
      }),
    ].join("\n")}\n`,
  );
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "cancelled",
      revision: 5,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: "t2",
      native_created: false,
      native_delivered: false,
    }),
  );

  const owner = new Owner(dir);
  try {
    const fact = await managedLifecycleFact({
      id: sessionId,
      provider: "antigravity",
      title: "stale false markers with completed history",
      cwd: root,
      pane_id: `kite-harness-${threadId}`,
      archived: true,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
    });
    expect(fact.persisted).toBe(false);
    await expect(owner.initialize()).rejects.toThrow("saved native session context is missing");
    expect(existsSync(sessionNewLog)).toBe(false);
  } finally {
    owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 6 P2-D: serveOwner SIGTERM cleans up surviving same-pgid descendant ignoring SIGTERM after native leader exits", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r6-p2d-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const toolPidFile = join(root, "tool-descendant.pid");
  const leaderFixture = join(root, "leader-with-stubborn-child.ts");
  writeFileSync(
    leaderFixture,
    `import { existsSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "88888888-9999-4aaa-8bbb-cccccccccccc";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
process.on("SIGTERM", () => {
  // Leader exits promptly (~100ms), leaving its same-pgid stubborn tool descendant running!
  setTimeout(() => process.exit(0), 100);
});
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    Bun.spawn(
      ["sh", "-c", 'trap "" TERM; printf "%s" "$$" > "$1"; sleep 30', "_", ${JSON.stringify(toolPidFile)}],
      { detached: false, stdin: "ignore", stdout: "ignore", stderr: "ignore" },
    );
    while (!existsSync(${JSON.stringify(toolPidFile)})) {
      await Bun.sleep(10);
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: "1".repeat(32),
      thread: threadId,
      provider: "antigravity",
      cwd: root,
      model: "",
      command: [process.execPath, leaderFixture],
    }),
  );

  const ownerModule = resolve("packages/providers/src/owner.ts");
  const sockPath = join(dir, "owner.sock");
  let proc: Bun.Subprocess | undefined;
  let toolPid: number | undefined;
  try {
    proc = Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { serveOwner } from ${JSON.stringify(ownerModule)}; await serveOwner(process.argv[1]);`,
        threadId,
      ],
      {
        stdin: "ignore",
        stdout: "ignore",
        stderr: "pipe",
        env: {
          ...process.env,
          KITE_HARNESS_STATE_DIR: harnessDir,
          KITE_DISABLE_ANTIGRAVITY_FAST_START: "1",
        },
      },
    );
    await waitFor(async () => existsSync(sockPath) && (await listening(sockPath)), 5000);
    await waitFor(
      () => existsSync(toolPidFile) && readFileSync(toolPidFile, "utf8").trim().length > 0,
      2000,
    );
    toolPid = Number(readFileSync(toolPidFile, "utf8").trim());
    expect(Number.isSafeInteger(toolPid) && toolPid > 1).toBe(true);
    expect(startTicks(toolPid)).toBeDefined();

    const t0 = performance.now();
    proc.kill("SIGTERM");
    const exitCode = await proc.exited;
    const elapsed = performance.now() - t0;

    expect(exitCode).toBe(0);
    expect(elapsed).toBeLessThan(2500);
    expect(startTicks(toolPid)).toBeUndefined();
    if (process.platform === "linux") {
      expect(existsSync(`/proc/${toolPid}`)).toBe(false);
    }
  } finally {
    try {
      proc?.kill("SIGKILL");
    } catch {
      /* already exited */
    }
    if (toolPid && startTicks(toolPid)) {
      try {
        process.kill(toolPid, "SIGKILL");
      } catch {
        /* already exited */
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 7 P1-1: ACP executableRecord, decide, answer, and strict command approval enforce pinned cwd identity and reject diverged record.cwd", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r7-p1-1-"));
  const harnessDir = join(root, "harnesses");
  const acpState = join(root, "acp-state");
  const projA = join(root, "projA");
  const projABak = join(root, "projA-bak");
  const projB = join(root, "projB");
  const current = join(root, "current");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(acpState, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, current);
  const realProjA = realpathSync(projA);
  const realProjB = realpathSync(projB);
  const statA = lstatSync(realProjA, { bigint: true });

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "a".repeat(32);
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "idle",
      revision: 1,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: null,
      resolved_cwd: realProjA,
      resolved_cwd_dev: statA.dev.toString(),
      resolved_cwd_ino: statA.ino.toString(),
      native_created: true,
      native_delivered: false,
    }),
  );

  const record: SessionRecord = {
    id: sessionId,
    provider: "antigravity",
    title: "Strict approval & child delegation",
    cwd: current,
    pane_id: `kite-harness-${threadId}`,
    reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
    delegation: {
      policy: "strict",
      parent: { machine: "local", sessionId: "b".repeat(32), provider: "codex" },
    },
  };

  let triggerRequest: ((msg: ObjectValue) => void) | undefined;
  let triggerEvent: ((msg: ObjectValue) => void) | undefined;
  const decisions: Array<{ id: unknown; decision: unknown }> = [];
  const control = new AcpControl(
    {
      machine: "local",
      terminalPath: "",
      workspaces: [root],
      defaultProvider: "antigravity",
      stateDirectory: acpState,
      inspect: async () => ({ state: "idle" }),
      backend: async (_rec, onEvent, onRequest) => {
        triggerEvent = onEvent as unknown as (msg: ObjectValue) => void;
        triggerRequest = onRequest as unknown as (msg: ObjectValue) => void;
        return {
          thread: threadId,
          model: "gemini-pro",
          effort: "low",
          status: "idle",
          models: [
            {
              model: "gemini-pro",
              supportedReasoningEfforts: [{ reasoningEffort: "low" }],
              defaultReasoningEffort: "low",
            },
          ],
          settings: [object(antigravityToolPermissionSetting(true))],
          call: async (method: string) => {
            if (method === "turn/start") {
              return { turn: { id: "turn-strict-1", status: "inProgress" } };
            }
            return {};
          },
          write: (msg) => {
            const m = object(msg);
            decisions.push({ id: m.id, decision: object(m.result).decision });
          },
          close: () => {},
        };
      },
    },
    {
      list: async () => [record],
      create: async () => {
        throw new Error("unused");
      },
    },
  );

  try {
    // 1. Start strict turn while current -> projA is valid.
    await control.submit(
      {
        sessionId,
        prompt: [{ type: "text", text: "run allowed command" }],
        allowCommands: ["echo ok"],
      },
      new AbortController().signal,
    );
    expect(triggerRequest).toBeDefined();

    // 2. Repoint current -> projB mid-turn!
    unlinkSync(current);
    symlinkSync(projB, current);

    // (a) toolInput.cwd = current (resolves to projB) -> MUST decline!
    triggerRequest?.({
      id: "req-current",
      method: "item/commandExecution/requestApproval",
      params: {
        threadId,
        command: "echo ok",
        cwd: realProjA,
        toolInput: { command: "echo ok", cwd: current },
      },
    });
    // (b) toolInput.cwd = projB -> MUST decline!
    triggerRequest?.({
      id: "req-projB",
      method: "item/commandExecution/requestApproval",
      params: {
        threadId,
        command: "echo ok",
        cwd: realProjA,
        toolInput: { command: "echo ok", cwd: realProjB },
      },
    });
    // (c) toolInput.cwd = realProjA (intact pinned dir) -> MUST accept!
    triggerRequest?.({
      id: "req-projA-intact",
      method: "item/commandExecution/requestApproval",
      params: {
        threadId,
        command: "echo ok",
        cwd: realProjA,
        toolInput: { command: "echo ok", cwd: realProjA },
      },
    });
    // (d) Move projA away and replace with symlink projA -> projB: even toolInput.cwd = realProjA -> MUST decline!
    renameSync(projA, projABak);
    symlinkSync(projB, projA);
    triggerRequest?.({
      id: "req-projA-swapped",
      method: "item/commandExecution/requestApproval",
      params: {
        threadId,
        command: "echo ok",
        cwd: realProjA,
        toolInput: { command: "echo ok", cwd: realProjA },
      },
    });

    expect(decisions).toEqual([
      { id: "req-current", decision: "decline" },
      { id: "req-projB", decision: "decline" },
      { id: "req-projA-intact", decision: "accept" },
      { id: "req-projA-swapped", decision: "decline" },
    ]);

    // 3. Restore projA while keeping current -> projB (diverged): decide() and answer() MUST reject via executableRecord()!
    unlinkSync(projA);
    renameSync(projABak, projA);
    const parent = { machine: "local", sessionId: "b".repeat(32), provider: "codex" };
    await expect(
      control.decide(
        { sessionId, parent, approvalId: "ap-1", decision: "accept" },
        new AbortController().signal,
      ),
    ).rejects.toThrow("session working directory diverged from pinned harness cwd");
    await expect(
      control.answer(
        { sessionId, parent, questionId: "q-1", answers: [] },
        new AbortController().signal,
      ),
    ).rejects.toThrow("session working directory diverged from pinned harness cwd");

    triggerEvent?.({
      method: "turn/completed",
      params: { threadId, turn: { id: "turn-strict-1", status: "completed" } },
    });
  } finally {
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 7 P1-2: claimLegacy catches TOCTOU symlink repoint during workLease and corrupt state.json fails closed", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r7-p1-2-"));
  const harnessDir = join(root, "harnesses");
  const acpState = join(root, "acp-state");
  const projA = join(root, "projA");
  const projB = join(root, "projB");
  const current = join(root, "current");
  mkdirSync(harnessDir, { recursive: true });
  mkdirSync(acpState, { recursive: true });
  mkdirSync(projA, { recursive: true });
  mkdirSync(projB, { recursive: true });
  symlinkSync(projA, current);
  const realProjA = realpathSync(projA);
  const statA = lstatSync(realProjA, { bigint: true });

  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "c".repeat(32);
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "idle",
      revision: 1,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: null,
      resolved_cwd: realProjA,
      resolved_cwd_dev: statA.dev.toString(),
      resolved_cwd_ino: statA.ino.toString(),
      native_created: true,
      native_delivered: false,
    }),
  );

  const record: SessionRecord = {
    id: sessionId,
    provider: "antigravity",
    title: "TOCTOU claimLegacy & corrupt state",
    cwd: current,
    pane_id: `kite-harness-${threadId}`,
    reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
  };

  let flipDuringList = true;
  const control = new AcpControl(
    {
      machine: "local",
      terminalPath: "",
      workspaces: [root],
      defaultProvider: "antigravity",
      stateDirectory: acpState,
      inspect: async () => ({ state: "idle" }),
    },
    {
      list: async () => {
        if (flipDuringList) {
          flipDuringList = false;
          // Repoint symlink current -> projB during workLease()'s async repo.list()!
          unlinkSync(current);
          symlinkSync(projB, current);
        }
        return [record];
      },
      create: async () => {
        throw new Error("unused");
      },
    },
  );

  try {
    // (a) TOCTOU flip during workLease() MUST reject claimLegacy() instead of succeeding with diverged cwd!
    await expect(control.claimLegacy(record)).rejects.toThrow(
      "session working directory diverged from pinned harness cwd",
    );

    // Restore current -> projA: claimLegacy() returns canonical projA and verifyRecordWriteCwd catches post-claim repoint!
    unlinkSync(current);
    symlinkSync(projA, current);
    const claim = await control.claimLegacy(record);
    try {
      expect(claim.cwd).toBe(realProjA);
      unlinkSync(current);
      symlinkSync(projB, current);
      expect(() => control.verifyRecordWriteCwd(record, claim.cwd)).toThrow(
        "session working directory diverged from pinned harness cwd",
      );
    } finally {
      claim.release();
    }

    // (b) Corrupt state.json on active harness MUST fail closed in pinnedHarnessCwd(), claimLegacy(), and submit()!
    unlinkSync(current);
    symlinkSync(projA, current);
    writeFileSync(join(dir, "state.json"), "{corrupt-json");
    expect(() => pinnedHarnessCwd(record)).toThrow("pinned session working directory unavailable");
    await expect(control.claimLegacy(record)).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    await expect(
      control.submit(
        { sessionId, prompt: [{ type: "text", text: "blocked on corrupt state" }] },
        new AbortController().signal,
      ),
    ).rejects.toThrow("pinned session working directory unavailable");

    // Also fail closed when state.json is replaced with empty JSON `{}` (Codex P1-2 residual) or stripped-resolved_cwd new-format state!
    unlinkSync(current);
    symlinkSync(projB, current);
    writeFileSync(join(dir, "state.json"), "{}");
    expect(() => pinnedHarnessCwd(record)).toThrow("pinned session working directory unavailable");
    await expect(control.claimLegacy(record)).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    await expect(
      control.submit(
        { sessionId, prompt: [{ type: "text", text: "blocked on empty json state" }] },
        new AbortController().signal,
      ),
    ).rejects.toThrow("pinned session working directory unavailable");
    const statusEmptyState = object(await control.status(sessionId));
    expect(statusEmptyState.cwdExists).toBe(false);
    expect(statusEmptyState.inWorkspace).toBe(false);

    writeFileSync(
      join(dir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "idle",
        revision: 2,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        turn_id: null,
        native_created: true,
        native_delivered: false,
      }),
    );
    expect(() => pinnedHarnessCwd(record)).toThrow("pinned session working directory unavailable");
    await expect(control.claimLegacy(record)).rejects.toThrow(
      "pinned session working directory unavailable",
    );

    // Also fail closed when owner.sock exists while state.json is missing!
    unlinkSync(join(dir, "state.json"));
    writeFileSync(join(dir, "owner.sock"), "");
    expect(() => pinnedHarnessCwd(record)).toThrow("pinned session working directory unavailable");
  } finally {
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 7 P1-3 & P2-5: async TOCTOU verifyCwd blocks restart/prompt/steer/skills after projA swap and restart() cleans up ignoring-SIGTERM old process group", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r7-p1-3-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const owners: Owner[] = [];
  let strayToolPid: number | undefined;
  try {
    // --- (a) TOCTOU during AcpAdapter.restart(): replace projA -> projB while waiting for old child exit -> ZERO spawn in projB ---
    {
      const projA = join(root, "a-projA");
      const projABak = join(root, "a-projA-bak");
      const projB = join(root, "a-projB");
      mkdirSync(projA, { recursive: true });
      mkdirSync(projB, { recursive: true });
      const spawnLog = join(root, "a-spawns.jsonl");
      const termFlag = join(root, "a-sigterm");
      const fixtureA = join(root, "a-fixture.ts");
      writeFileSync(
        fixtureA,
        `import { appendFileSync, writeFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "11111111-aaaa-4bbb-8ccc-111111111111";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
process.on("SIGTERM", () => {
  writeFileSync(${JSON.stringify(termFlag)}, "sigterm");
  setTimeout(() => process.exit(0), 250);
});
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    appendFileSync(${JSON.stringify(spawnLog)}, JSON.stringify({ pid: process.pid, cwd: process.cwd() }) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
      );
      const threadId = crypto.randomUUID();
      const dir = join(harnessDir, threadId);
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        join(dir, "session.json"),
        JSON.stringify({
          id: "1".repeat(32),
          thread: threadId,
          provider: "antigravity",
          cwd: projA,
          model: "",
          command: [process.execPath, fixtureA],
        }),
      );
      const owner = new Owner(dir);
      owners.push(owner);
      await owner.initialize();
      expect(readFileSync(spawnLog, "utf8").trim().split("\n")).toHaveLength(1);

      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "restart while projA gets swapped" }],
      });
      await waitFor(() => existsSync(termFlag), 3000);
      // Swap projA -> projB MID-RESTART while AcpAdapter waits for old child exit!
      renameSync(projA, projABak);
      symlinkSync(projB, projA);

      await waitFor(
        () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "failed",
        4000,
      );
      expect(
        object(object(parse(readFileSync(join(dir, "state.json"), "utf8"))).last_error),
      ).toEqual({ message: "pinned session working directory unavailable" });
      // Strictly ONE spawn (the initial projA spawn); ZERO second spawn in projB!
      expect(readFileSync(spawnLog, "utf8").trim().split("\n")).toHaveLength(1);
      await owner.shutdown();
    }

    // --- (b) TOCTOU during select("model") before session/prompt -> rejects before session/prompt ---
    {
      const projA = join(root, "b-projA");
      const projABak = join(root, "b-projA-bak");
      const projB = join(root, "b-projB");
      mkdirSync(projA, { recursive: true });
      mkdirSync(projB, { recursive: true });
      const selectFlag = join(root, "b-select-started");
      const promptLog = join(root, "b-prompts.jsonl");
      const fixtureB = join(root, "b-fixture.ts");
      writeFileSync(
        fixtureB,
        `import { appendFileSync, writeFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "22222222-aaaa-4bbb-8ccc-222222222222";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let curModel = "gemini-pro";
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: curModel, options: [{ value: "gemini-pro", name: "gemini-pro" }, { value: "gemini-flash", name: "gemini-flash" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }, { modelId: "gemini-flash-low", name: "Flash (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    if (p.configId === "model") {
      writeFileSync(${JSON.stringify(selectFlag)}, "selecting");
      await Bun.sleep(150);
      curModel = p.value;
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    appendFileSync(${JSON.stringify(promptLog)}, JSON.stringify(p.prompt) + "\\n");
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`,
      );
      const threadId = crypto.randomUUID();
      const dir = join(harnessDir, threadId);
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        join(dir, "session.json"),
        JSON.stringify({
          id: "2".repeat(32),
          thread: threadId,
          provider: "antigravity",
          cwd: projA,
          model: "",
          command: [process.execPath, fixtureB],
        }),
      );
      const owner = new Owner(dir);
      owners.push(owner);
      await owner.initialize();

      await owner.request("turn/start", {
        threadId,
        model: "gemini-flash",
        effort: "low",
        input: [{ type: "text", text: "must not reach session/prompt" }],
      });
      await waitFor(() => existsSync(selectFlag), 3000);
      // Swap projA -> projB while select("model") is in flight!
      renameSync(projA, projABak);
      symlinkSync(projB, projA);

      await waitFor(
        () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "failed",
        4000,
      );
      expect(
        object(object(parse(readFileSync(join(dir, "state.json"), "utf8"))).last_error),
      ).toEqual({ message: "pinned session working directory unavailable" });
      expect(existsSync(promptLog)).toBe(false);
      await owner.shutdown();
    }

    // --- (c) Active hold turn: replacing projA inode rejects skills/list AND turn/steer ---
    {
      const projA = join(root, "c-projA");
      const projABak = join(root, "c-projA-bak");
      mkdirSync(projA, { recursive: true });
      const realProjA = realpathSync(projA);
      const promptLog = join(root, "c-prompts.jsonl");
      const fixtureC = join(root, "c-fixture.ts");
      writeFileSync(
        fixtureC,
        `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "33333333-aaaa-4bbb-8ccc-333333333333";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
let heldId: number | null = null;
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  const p = msg.params ?? {};
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "available_commands_update", availableCommands: [{ name: "c-skill", description: "Skill C" }] } } });
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    const text = (p.prompt ?? []).map((b: { text?: string }) => b.text ?? "").join("\\n");
    appendFileSync(${JSON.stringify(promptLog)}, text + "\\n");
    if (text === "hold") heldId = msg.id;
    else send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  } else if (msg.method === "session/cancel") {
    if (heldId !== null) {
      const id = heldId;
      heldId = null;
      send({ jsonrpc: "2.0", id, result: { stopReason: "cancelled" } });
    }
  }
}
`,
      );
      const threadId = crypto.randomUUID();
      const dir = join(harnessDir, threadId);
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        join(dir, "session.json"),
        JSON.stringify({
          id: "3".repeat(32),
          thread: threadId,
          provider: "antigravity",
          cwd: projA,
          model: "",
          command: [process.execPath, fixtureC],
        }),
      );
      const owner = new Owner(dir);
      owners.push(owner);
      await owner.initialize();

      const started = object(
        await owner.request("turn/start", {
          threadId,
          model: "gemini-pro",
          effort: "low",
          input: [{ type: "text", text: "hold" }],
        }),
      );
      const turnId = string(object(started.turn).id);
      await waitFor(
        () => existsSync(promptLog) && readFileSync(promptLog, "utf8").includes("hold"),
      );

      // Replace projA with a brand-new directory inode while hold turn is active!
      renameSync(projA, projABak);
      mkdirSync(projA, { recursive: true });

      await expect(owner.request("skills/list", { cwds: [realProjA] })).rejects.toThrow(
        "pinned session working directory unavailable",
      );
      await expect(
        owner.request("turn/steer", {
          threadId,
          expectedTurnId: turnId,
          model: "gemini-pro",
          effort: "low",
          input: [{ type: "text", text: "steered-after-inode-swap" }],
        }),
      ).rejects.toThrow("pinned session working directory unavailable");
      expect(readFileSync(promptLog, "utf8").trim().split("\n")).toEqual(["hold"]);
      await owner.shutdown();
    }

    // --- (d) P2-5: permission-switch restart() cleans up ignoring-SIGTERM descendant in old process group ---
    {
      const projA = join(root, "d-projA");
      mkdirSync(projA, { recursive: true });
      const toolPidFile = join(root, "d-tool.pid");
      const fixtureD = join(root, "d-fixture.ts");
      writeFileSync(
        fixtureD,
        `import { existsSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "44444444-aaaa-4bbb-8ccc-444444444444";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
process.on("SIGTERM", () => {
  setTimeout(() => process.exit(0), 80);
});
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    if (!existsSync(${JSON.stringify(toolPidFile)})) {
      Bun.spawn(
        ["sh", "-c", 'trap "" TERM; printf "%s" "$$" > "$1"; sleep 30', "_", ${JSON.stringify(toolPidFile)}],
        { detached: false, stdin: "ignore", stdout: "ignore", stderr: "ignore" },
      );
      while (!existsSync(${JSON.stringify(toolPidFile)})) {
        await Bun.sleep(10);
      }
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`,
      );
      const threadId = crypto.randomUUID();
      const dir = join(harnessDir, threadId);
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        join(dir, "session.json"),
        JSON.stringify({
          id: "4".repeat(32),
          thread: threadId,
          provider: "antigravity",
          cwd: projA,
          model: "",
          command: [process.execPath, fixtureD],
        }),
      );
      const owner = new Owner(dir);
      owners.push(owner);
      await owner.initialize();
      await waitFor(
        () => existsSync(toolPidFile) && readFileSync(toolPidFile, "utf8").trim().length > 0,
        2000,
      );
      strayToolPid = Number(readFileSync(toolPidFile, "utf8").trim());
      expect(startTicks(strayToolPid)).toBeDefined();

      // Permission-switch triggers AcpAdapter.restart(), which MUST kill old process-group descendant before completing!
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "switch to default and reap old pgid" }],
      });
      await waitFor(
        () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "done",
        5000,
      );
      expect(startTicks(strayToolPid)).toBeUndefined();
      if (process.platform === "linux") {
        expect(existsSync(`/proc/${strayToolPid}`)).toBe(false);
      }
      await owner.shutdown();
    }
  } finally {
    for (const o of owners) await o.shutdown().catch(() => {});
    if (strayToolPid && startTicks(strayToolPid)) {
      try {
        process.kill(strayToolPid, "SIGKILL");
      } catch {
        /* already exited */
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 7 P2-4: unified native_delivered=true refusal fails closed in BOTH managedLifecycleFact and Owner when native_created=false and native.json is missing", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r7-p2-4-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const sessionNewLog = join(root, "p24-session-new.log");
  const spyScript = join(root, "p24-spy.ts");
  writeFileSync(
    spyScript,
    `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/new") {
    appendFileSync(${JSON.stringify(sessionNewLog)}, "session/new\\n");
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "unexpected session/new" } });
  }
}
`,
  );

  const threadId = crypto.randomUUID();
  const dir = join(harnessDir, threadId);
  mkdirSync(dir, { recursive: true });
  const sessionId = "5".repeat(32);
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: sessionId,
      thread: threadId,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "native_delivered=true with native_created=false",
      command: [process.execPath, spyScript],
      model: "",
    }),
  );
  writeFileSync(
    join(dir, "history.jsonl"),
    `${[
      JSON.stringify({
        id: "t1:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t1", failed: false },
      }),
      JSON.stringify({
        id: "t1:task_aborted",
        type: "event_msg",
        payload: { type: "task_aborted", turn_id: "t1", failed: false },
      }),
    ].join("\n")}\n`,
  );
  writeFileSync(
    join(dir, "state.json"),
    JSON.stringify({
      protocol: 2,
      status: "cancelled",
      revision: 3,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: "t1",
      native_created: false,
      native_delivered: true,
    }),
  );

  const owner = new Owner(dir);
  try {
    const fact = await managedLifecycleFact({
      id: sessionId,
      provider: "antigravity",
      title: "native_delivered=true with native_created=false",
      cwd: root,
      pane_id: `kite-harness-${threadId}`,
      archived: true,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
    });
    expect(fact.persisted).toBe(false);
    await expect(owner.initialize()).rejects.toThrow("saved native session context is missing");
    expect(existsSync(sessionNewLog)).toBe(false);
  } finally {
    owner.close();
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 8 #1: birthtimeNs detects rapid rmSync + mkdirSync directory recreate in Owner & AcpControl even on ext4 inode reuse", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r8-btime-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const owners: Owner[] = [];
  try {
    const projA = join(root, "projA");
    mkdirSync(projA, { recursive: true });
    const realProjA = realpathSync(projA);
    const statBefore = lstatSync(realProjA, { bigint: true });
    const hasBirthtime = typeof statBefore.birthtimeNs === "bigint" && statBefore.birthtimeNs > 0n;

    const threadId = crypto.randomUUID();
    const sessionId = "6".repeat(32);
    const dir = join(harnessDir, threadId);
    mkdirSync(dir, { recursive: true });
    const btimeFixture = join(root, "btime-fixture.ts");
    writeFileSync(
      btimeFixture,
      `import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "66666666-aaaa-4bbb-8ccc-666666666666";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
    );
    writeFileSync(
      join(dir, "session.json"),
      JSON.stringify({
        id: sessionId,
        thread: threadId,
        provider: "antigravity",
        route: "",
        cwd: realProjA,
        title: "birthtime pin test",
        command: [process.execPath, btimeFixture],
        model: "",
      }),
    );

    const owner1 = new Owner(dir);
    owners.push(owner1);
    await owner1.initialize();

    const state1 = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    expect(state1.resolved_cwd).toBe(realProjA);
    expect(state1.resolved_cwd_dev).toBe(statBefore.dev.toString());
    expect(state1.resolved_cwd_ino).toBe(statBefore.ino.toString());
    if (hasBirthtime) {
      expect(state1.resolved_cwd_birthtime_ns).toBe(statBefore.birthtimeNs.toString());
    }

    // Editing files inside projA MUST keep birthtimeNs stable and allow requests to keep working.
    writeFileSync(join(realProjA, "edit.txt"), "still same dir");
    const statAfterEdit = lstatSync(realProjA, { bigint: true });
    if (hasBirthtime) {
      expect(statAfterEdit.birthtimeNs).toBe(statBefore.birthtimeNs);
    }
    const skillsOk = object(await owner1.request("skills/list", { cwds: [realProjA] }));
    expect(array(skillsOk.data).length).toBeGreaterThan(0);

    // Rapid rmSync + mkdirSync loop: recreated directory MUST fail closed in live Owner, cold Owner, and AcpControl.
    let observedBirthtimeChange = false;
    for (let i = 0; i < 5; i++) {
      rmSync(realProjA, { recursive: true, force: true });
      mkdirSync(realProjA);
      const stNew = lstatSync(realProjA, { bigint: true });
      if (hasBirthtime && stNew.birthtimeNs !== statBefore.birthtimeNs) {
        observedBirthtimeChange = true;
      }
      await expect(owner1.request("skills/list", { cwds: [realProjA] })).rejects.toThrow(
        "pinned session working directory unavailable",
      );
    }
    if (hasBirthtime) {
      expect(observedBirthtimeChange).toBe(true);
    }

    await owner1.shutdown();

    // Deterministic ext4 inode-reuse check: rewrite state.json so (dev, ino) MATCH the recreated dir
    // while resolved_cwd_birthtime_ns retains the old directory's birthtime (or a strictly older value).
    const stRecreated = lstatSync(realProjA, { bigint: true });
    if (hasBirthtime) {
      const oldBirthtime =
        statBefore.birthtimeNs !== stRecreated.birthtimeNs
          ? statBefore.birthtimeNs.toString()
          : (stRecreated.birthtimeNs - 1n).toString();
      expect(() =>
        verifyPinnedCwdIdentity({
          cwd: realProjA,
          dev: stRecreated.dev.toString(),
          ino: stRecreated.ino.toString(),
          birthtimeNs: oldBirthtime,
        }),
      ).toThrow("pinned session working directory unavailable");
      expect(() =>
        verifyPinnedCwdIdentity(
          realProjA,
          stRecreated.dev.toString(),
          stRecreated.ino.toString(),
          oldBirthtime,
        ),
      ).toThrow("pinned session working directory unavailable");

      writeFileSync(
        join(dir, "state.json"),
        JSON.stringify({
          ...state1,
          resolved_cwd_dev: stRecreated.dev.toString(),
          resolved_cwd_ino: stRecreated.ino.toString(),
          resolved_cwd_birthtime_ns: oldBirthtime,
        }),
      );

      const record: SessionRecord = {
        id: sessionId,
        provider: "antigravity",
        title: "birthtime pin test",
        cwd: realProjA,
        pane_id: `kite-harness-${threadId}`,
        archived: false,
        reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: threadId },
      };
      const acpState = join(root, "acp-state");
      mkdirSync(acpState, { recursive: true });
      const control = new AcpControl(
        {
          machine: "local",
          terminalPath: "",
          workspaces: [realpathSync(root)],
          defaultProvider: "antigravity",
          stateDirectory: acpState,
          inspect: async () => ({ state: "idle" }),
        },
        {
          list: async () => [record],
          create: async () => {
            throw new Error("unused");
          },
        },
      );
      await expect(control.claimLegacy(record)).rejects.toThrow(
        "pinned session working directory unavailable",
      );
      await expect(
        control.submit(
          { sessionId, prompt: [{ type: "text", text: "blocked by birthtime mismatch" }] },
          new AbortController().signal,
        ),
      ).rejects.toThrow("pinned session working directory unavailable");

      const coldOwner = new Owner(dir);
      owners.push(coldOwner);
      await expect(coldOwner.initialize()).rejects.toThrow(
        "pinned session working directory unavailable",
      );

      // Malformed resolved_cwd_birthtime_ns MUST also fail closed in both pinnedHarnessCwd and Owner.
      for (const badBtime of ["not-a-number", "0"]) {
        writeFileSync(
          join(dir, "state.json"),
          JSON.stringify({
            ...state1,
            resolved_cwd_dev: stRecreated.dev.toString(),
            resolved_cwd_ino: stRecreated.ino.toString(),
            resolved_cwd_birthtime_ns: badBtime,
          }),
        );
        expect(() => pinnedHarnessCwd(record)).toThrow(
          "pinned session working directory unavailable",
        );
        const badBtimeOwner = new Owner(dir);
        owners.push(badBtimeOwner);
        await expect(badBtimeOwner.initialize()).rejects.toThrow(
          "pinned session working directory unavailable",
        );
      }
    }
  } finally {
    for (const o of owners) await o.shutdown().catch(() => {});
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 8 #2: direct cold Owner.initialize() fails closed when resolved_cwd is stripped from new-format protocol-2 state.json", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r8-strip-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const owners: Owner[] = [];
  try {
    const projA = join(root, "projA");
    const projB = join(root, "projB");
    const current = join(root, "current");
    mkdirSync(projA, { recursive: true });
    mkdirSync(projB, { recursive: true });
    symlinkSync(projA, current);

    const cwdLog = join(root, "spawn-cwd.log");
    const spyFixture = join(root, "strip-spy.ts");
    writeFileSync(
      spyFixture,
      `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "77777777-aaaa-4bbb-8ccc-777777777777";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
appendFileSync(${JSON.stringify(cwdLog)}, process.cwd() + "\\n");
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  }
}
`,
    );

    const threadId = crypto.randomUUID();
    const dir = join(harnessDir, threadId);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "session.json"),
      JSON.stringify({
        id: "7".repeat(32),
        thread: threadId,
        provider: "antigravity",
        route: "",
        cwd: current,
        title: "strip resolved_cwd cold owner test",
        command: [process.execPath, spyFixture],
        model: "",
      }),
    );

    const owner1 = new Owner(dir);
    owners.push(owner1);
    await owner1.initialize();
    await owner1.shutdown();
    const initialSpawns = readFileSync(cwdLog, "utf8").trim().split("\n");
    expect(initialSpawns).toEqual([realpathSync(projA)]);

    // Repoint symlink current -> projB and strip resolved_cwd* from new-format protocol-2 state.json!
    unlinkSync(current);
    symlinkSync(projB, current);
    const savedState = object(parse(readFileSync(join(dir, "state.json"), "utf8")));
    const strippedState: ObjectValue = { ...savedState };
    delete strippedState.resolved_cwd;
    delete strippedState.resolved_cwd_dev;
    delete strippedState.resolved_cwd_ino;
    delete strippedState.resolved_cwd_birthtime_ns;
    writeFileSync(join(dir, "state.json"), JSON.stringify(strippedState));

    // Direct cold Owner MUST fail closed instead of following current -> projB!
    const owner2 = new Owner(dir);
    owners.push(owner2);
    await expect(owner2.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(readFileSync(cwdLog, "utf8").trim().split("\n")).toEqual([realpathSync(projA)]);

    // Also verify stripped resolved_cwd with native_created: false (no native.json) fails closed too!
    rmSync(join(dir, "native.json"), { force: true });
    writeFileSync(
      join(dir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "idle",
        revision: 2,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        turn_id: null,
        native_created: false,
        native_delivered: false,
      }),
    );
    const owner3 = new Owner(dir);
    owners.push(owner3);
    await expect(owner3.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(readFileSync(cwdLog, "utf8").trim().split("\n")).toEqual([realpathSync(projA)]);

    // Corrupt `{}` or broken JSON state.json on direct cold Owner MUST also fail closed!
    for (const badRaw of ["{}", "{broken"]) {
      writeFileSync(join(dir, "state.json"), badRaw);
      const ownerBad = new Owner(dir);
      owners.push(ownerBad);
      await expect(ownerBad.initialize()).rejects.toThrow(
        "pinned session working directory unavailable",
      );
    }
    expect(readFileSync(cwdLog, "utf8").trim().split("\n")).toEqual([realpathSync(projA)]);
  } finally {
    for (const o of owners) await o.shutdown().catch(() => {});
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 8 #3: interrupting permission-switch restart() mid-wait immediately SIGKILLs old ignoring-SIGTERM descendant while Owner remains open", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r8-restart-abort-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;

  const owners: Owner[] = [];
  let leaderPid = 0;
  let toolPid = 0;
  try {
    const projA = join(root, "projA");
    mkdirSync(projA, { recursive: true });
    const leaderPidFile = join(root, "leader.pid");
    const toolPidFile = join(root, "tool.pid");
    const fixture = join(root, "stubborn-restart-fixture.ts");
    writeFileSync(
      fixture,
      `import { existsSync, writeFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const sid = "88888888-aaaa-4bbb-8ccc-888888888888";
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
// Ignore SIGTERM completely so AcpAdapter.restart() stays in waitForChildGroupExit until aborted or timed out!
process.on("SIGTERM", () => {});
const configOptions = () => [
  { id: "model", name: "Model", type: "select", category: "model", currentValue: "gemini-pro", options: [{ value: "gemini-pro", name: "gemini-pro" }] },
  { id: "thought_level", name: "Thinking", type: "select", category: "thought_level", currentValue: "low", options: [{ value: "low", name: "low" }] },
  { id: "mode", name: "Mode", type: "select", category: "mode", currentValue: "default", options: [{ value: "default", name: "default" }] },
];
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    if (!existsSync(${JSON.stringify(leaderPidFile)})) {
      writeFileSync(${JSON.stringify(leaderPidFile)}, String(process.pid));
      Bun.spawn(
        ["sh", "-c", 'trap "" TERM; printf "%s" "$$" > "$1"; sleep 30', "_", ${JSON.stringify(toolPidFile)}],
        { detached: false, stdin: "ignore", stdout: "ignore", stderr: "ignore" },
      );
      while (!existsSync(${JSON.stringify(toolPidFile)})) {
        await Bun.sleep(10);
      }
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  } else if (msg.method === "session/list") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessions: [{ sessionId: sid }] } });
  } else if (msg.method === "session/new" || msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: sid, configOptions: configOptions(), models: { availableModels: [{ modelId: "gemini-pro-low", name: "Pro (Low)" }] } } });
  } else if (msg.method === "session/set_config_option") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: configOptions() } });
  } else if (msg.method === "session/prompt") {
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}
`,
    );

    const threadId = crypto.randomUUID();
    const dir = join(harnessDir, threadId);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "session.json"),
      JSON.stringify({
        id: "8".repeat(32),
        thread: threadId,
        provider: "antigravity",
        route: "",
        cwd: projA,
        title: "aborted restart sigkill pgid",
        command: [process.execPath, fixture],
        model: "",
      }),
    );

    const owner = new Owner(dir);
    owners.push(owner);
    await owner.initialize();

    await waitFor(
      () =>
        existsSync(leaderPidFile) &&
        existsSync(toolPidFile) &&
        readFileSync(toolPidFile, "utf8").trim().length > 0,
      2000,
    );
    leaderPid = Number(readFileSync(leaderPidFile, "utf8").trim());
    toolPid = Number(readFileSync(toolPidFile, "utf8").trim());
    expect(startTicks(leaderPid)).toBeDefined();
    expect(startTicks(toolPid)).toBeDefined();

    // Start a permission-switch turn -> triggers AcpAdapter.restart() which blocks waiting for stubborn old child!
    const started = object(
      await owner.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        sessionSettings: { tool_permission: "default" },
        input: [{ type: "text", text: "switch permission then interrupt" }],
      }),
    );
    const turnId = string(object(started.turn).id);
    await waitFor(() => owner["isNativeRestarting"](), 2000);
    await Bun.sleep(60);

    // Interrupt mid-restart: MUST cancel promptly AND immediately SIGKILL old -pgid while Owner stays open!
    const cancelStart = performance.now();
    await owner.request("turn/interrupt", { threadId, turnId });
    await waitFor(
      () => object(parse(readFileSync(join(dir, "state.json"), "utf8"))).status === "cancelled",
      2000,
    );
    const cancelElapsedMs = performance.now() - cancelStart;
    expect(cancelElapsedMs).toBeLessThan(1000);

    // CRITICAL: Owner is STILL OPEN right here — old stubborn leader and ignoring-SIGTERM descendant MUST already be dead!
    expect(startTicks(leaderPid)).toBeUndefined();
    expect(startTicks(toolPid)).toBeUndefined();
    if (process.platform === "linux") {
      expect(existsSync(`/proc/${leaderPid}`)).toBe(false);
      expect(existsSync(`/proc/${toolPid}`)).toBe(false);
    }

    await owner.shutdown();
  } finally {
    for (const o of owners) await o.shutdown().catch(() => {});
    for (const pid of [toolPid, leaderPid]) {
      if (pid && startTicks(pid)) {
        try {
          process.kill(pid, "SIGKILL");
        } catch {
          /* already exited */
        }
      }
    }
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    rmSync(root, { recursive: true, force: true });
  }
});

test("Round 9 P1-1: stripped resolved_cwd with temporarily unlinked symlink + warm catalog still fails closed on Owner.initialize() and never spawns in recreated projB", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-agy-r9-p1-1-"));
  const harnessDir = join(root, "harnesses");
  mkdirSync(harnessDir, { recursive: true });
  const prevStateDir = process.env.KITE_HARNESS_STATE_DIR;
  const prevHome = process.env.HOME;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.HOME = root;

  const owners: Owner[] = [];
  try {
    const projA = join(root, "projA");
    const projB = join(root, "projB");
    const current = join(root, "current");
    mkdirSync(projA, { recursive: true });
    mkdirSync(projB, { recursive: true });
    symlinkSync(projA, current);

    const spyLog = join(root, "r9-p1-1-spy.log");
    const spyFixture = join(root, "r9-p1-1-fixture.ts");
    writeFileSync(
      spyFixture,
      `import { appendFileSync } from "node:fs";
import { lines } from ${JSON.stringify(resolve("packages/runtime/src/index.ts"))};
const send = (v: unknown) => process.stdout.write(JSON.stringify(v) + "\\n");
appendFileSync(${JSON.stringify(spyLog)}, "spawn:" + process.cwd() + "\\n");
for await (const line of lines(Bun.stdin.stream(), 4 * 1024 * 1024)) {
  const msg = JSON.parse(line);
  appendFileSync(${JSON.stringify(spyLog)}, "rpc:" + String(msg.method) + "\\n");
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentInfo: { name: "Antigravity ACP Server", version: "1.0" }, agentCapabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  }
}
`,
    );

    const cmd = [process.execPath, spyFixture];
    writeAntigravityCatalogCache(cmd, makeCatalogSnapshot(), process.env, projA);

    const threadId = crypto.randomUUID();
    const dir = join(harnessDir, threadId);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "session.json"),
      JSON.stringify({
        id: "9".repeat(32),
        thread: threadId,
        provider: "antigravity",
        route: "",
        cwd: current,
        title: "stripped resolved_cwd with unlinked symlink",
        command: cmd,
        model: "",
      }),
    );
    // New-format protocol-2 state.json with resolved_cwd* stripped!
    writeFileSync(
      join(dir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "idle",
        revision: 2,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        turn_id: null,
        native_created: false,
        native_delivered: false,
      }),
    );

    // Temporarily unlink symlink `current` so capturePinnedCwdIdentity(this.info.cwd) returns undefined!
    unlinkSync(current);

    const owner1 = new Owner(dir);
    owners.push(owner1);
    await expect(owner1.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );

    // Even if `current -> projB` is then recreated, neither existing owner1 nor a fresh cold owner may run in projB!
    symlinkSync(projB, current);
    await expect(
      owner1.request("turn/start", {
        threadId,
        model: "gemini-pro",
        effort: "low",
        input: [{ type: "text", text: "must never reach projB" }],
      }),
    ).rejects.toThrow("pinned session working directory unavailable");

    const owner2 = new Owner(dir);
    owners.push(owner2);
    await expect(owner2.initialize()).rejects.toThrow(
      "pinned session working directory unavailable",
    );
    expect(existsSync(spyLog)).toBe(false);
  } finally {
    for (const o of owners) await o.shutdown().catch(() => {});
    if (prevStateDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevStateDir;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  }
});
