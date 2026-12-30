import { afterAll, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { type ObjectValue, object, type SessionRecord } from "@kite/protocol";
import { live, startTicks } from "@kite/runtime";
import { catalogRead, catalogWrite } from "../src/catalog";
import {
  budgetedCodexCommand,
  codexAgentStatus,
  paneKey,
  readRegistry,
  reconcileAgentSessions,
  registryPath,
  reportSessionBinding,
  sameReference,
  sessionCreateOpen,
  sessionOpen,
  terminalRequest,
} from "../src/codex";

const root = mkdtempSync(join(tmpdir(), "kite-codex-binding-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));

function coreFixture(ignore: boolean): { binary: string; state: string } {
  const dir = mkdtempSync(join(root, "bind-"));
  const binary = join(dir, "herdr-core");
  const state = join(dir, "labels.json");
  writeFileSync(state, JSON.stringify({ kite_agent: "codex", kite_session_id: "stale" }));
  writeFileSync(
    binary,
    `#!${process.execPath}
import {readFileSync,writeFileSync} from "node:fs";
const request=JSON.parse(await Bun.stdin.text());
if(request.method!=="terminal.label")throw new Error("unexpected mutation");
const file=${JSON.stringify(state)};
if(!${ignore})writeFileSync(file,JSON.stringify(request.params.labels));
console.log(JSON.stringify({id:request.id,jsonrpc:"2.0",result:{address:request.params.terminal,labels:JSON.parse(readFileSync(file,"utf8"))}}));`,
  );
  chmodSync(binary, 0o700);
  return { binary, state };
}

test("Core applies and verifies the provider binding", async () => {
  const { binary, state } = coreFixture(false);
  await reportSessionBinding("hc:t1", binary, "original-thread");
  expect(JSON.parse(readFileSync(state, "utf8"))).toEqual({
    kite_agent: "codex",
    kite_session_id: "original-thread",
  });
});
test("rejects stale terminal labels after binding", async () => {
  const { binary, state } = coreFixture(true);
  await expect(reportSessionBinding("hc:t1", binary, "original-thread")).rejects.toThrow(
    "did not apply",
  );
  expect(JSON.parse(readFileSync(state, "utf8")).kite_session_id).toBe("stale");
});

function agent(thread: string, pane = "hc:parent"): ObjectValue {
  return {
    terminal_id: "parent-terminal",
    pane_id: pane,
    agent: "codex",
    agent_status: "working",
    interactive_ready: true,
    agent_session: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
  };
}

test("nested Codex hook cannot replace the parent pane's history or chat target", async () => {
  // A separate codex exec inherits the pane and reports itself; it is not loaded in the pane owner.
  const reported = agent("child-thread");
  const [parent] = await reconcileAgentSessions([reported], async () => ["parent-thread"]);
  expect(parent?.agent_session).toEqual(agent("parent-thread").agent_session);
  expect(parent?.terminal_id).toBe(reported.terminal_id);
  expect(parent?.agent_status).toBe("working");
  expect(parent?.interactive_ready).toBe(true);
  expect(reported.agent_session).toEqual(agent("child-thread").agent_session);
});

test("real thread changes and independently managed child panes keep their own identity", async () => {
  const agents = [agent("new-parent-thread"), agent("child-thread", "hc:child")];
  expect(
    await reconcileAgentSessions(agents, async (pane) =>
      pane === "hc:parent" ? ["old-parent-thread", "new-parent-thread"] : ["child-thread"],
    ),
  ).toEqual(agents);
});

test("unavailable or ambiguous owners never turn an inherited report into a chat target", async () => {
  for (const loaded of [[], ["parent-thread", "other-thread"]]) {
    const [pending] = await reconcileAgentSessions([agent("child-thread")], async () => loaded);
    expect(pending?.agent_session).toBeNull();
    expect(pending?.interactive_ready).toBe(false);
  }
  const [unavailable] = await reconcileAgentSessions([agent("child-thread")], async () => {
    throw new Error("owner temporarily unavailable");
  });
  expect(unavailable?.agent_session).toBeNull();
  expect(unavailable?.terminal_id).toBe("parent-terminal");
});

test("external Codex terminals and other providers retain native discovery", async () => {
  const external = agent("external-thread"),
    claude = { ...agent("claude-thread"), agent: "claude" };
  const inspected: string[] = [];
  expect(
    await reconcileAgentSessions([external, claude], async (pane) => {
      inspected.push(pane);
      return undefined;
    }),
  ).toEqual([external, claude]);
  expect(inspected).toEqual(["hc:parent"]);
});

test("unsupported methods preserve the caller ID without changing Core labels", async () => {
  const { binary, state } = coreFixture(false);
  const reply = await terminalRequest(binary, { id: "phone-request-17", method: "invalid.method" });
  expect(reply).toMatchObject({ id: "phone-request-17", error: { code: "unsupported_method" } });
  expect(JSON.parse(readFileSync(state, "utf8")).kite_session_id).toBe("stale");
});

test("codexAgentStatus maps authoritative app-server thread status accurately", () => {
  expect(codexAgentStatus({ type: "idle" }, "working")).toBe("idle");
  expect(codexAgentStatus({ type: "idle" }, "blocked")).toBe("idle");
  expect(codexAgentStatus({ type: "idle" }, "done")).toBe("done");
  expect(codexAgentStatus({ type: "active", activeFlags: [] }, "done")).toBe("working");
  expect(codexAgentStatus({ type: "active", activeFlags: ["waitingOnApproval"] }, "working")).toBe(
    "blocked",
  );
  expect(codexAgentStatus({ type: "active", activeFlags: ["waitingOnUserInput"] }, "working")).toBe(
    "blocked",
  );
  expect(codexAgentStatus({ type: "systemError" }, "working")).toBe("failed");
  expect(codexAgentStatus({ type: "notLoaded" }, "working")).toBeUndefined();
});

test("reconcileAgentSessions overrides stale Herdr working status with owner thread status", async () => {
  const [idle] = await reconcileAgentSessions(
    [agent("parent-thread")],
    async () => ["parent-thread"],
    async () => ({ type: "idle" }),
  );
  expect(idle?.agent_status).toBe("idle");

  const [done] = await reconcileAgentSessions(
    [{ ...agent("parent-thread"), agent_status: "done" }],
    async () => ["parent-thread"],
    async () => ({ type: "idle" }),
  );
  expect(done?.agent_status).toBe("done");

  const [working] = await reconcileAgentSessions(
    [{ ...agent("parent-thread"), agent_status: "done" }],
    async () => ["parent-thread"],
    async () => ({ type: "active", activeFlags: [] }),
  );
  expect(working?.agent_status).toBe("working");

  const [blocked] = await reconcileAgentSessions(
    [agent("parent-thread")],
    async () => ["parent-thread"],
    async () => ({ type: "active", activeFlags: ["waitingOnApproval"] }),
  );
  expect(blocked?.agent_status).toBe("blocked");

  const [preservedOnError] = await reconcileAgentSessions(
    [agent("parent-thread")],
    async () => ["parent-thread"],
    async () => {
      throw new Error("thread/read failed");
    },
  );
  expect(preservedOnError?.agent_status).toBe("working");
  expect(preservedOnError?.agent_session).toEqual(agent("parent-thread").agent_session);

  const [unloaded] = await reconcileAgentSessions([agent("parent-thread")], async () => []);
  expect(unloaded?.agent_session).toBeNull();
  expect(unloaded?.agent_status).toBe("idle");

  const [launching] = await reconcileAgentSessions(
    [{ ...agent("parent-thread"), launch_pending: true }],
    async () => [],
  );
  expect(launching?.agent_status).toBe("working");
});

test("owner handles are validated independently of the native thread source", async () => {
  const thread = "11111111-2222-3333-4444-555555555555";
  expect(() => paneKey("retired:slot")).toThrow("invalid pane ID");
  expect(paneKey("hc:t1")).toHaveLength(20);
  expect(paneKey(`codex:${thread}`)).toHaveLength(20);
  expect(() => paneKey("../bad")).toThrow("invalid pane ID");

  const codexRecord: SessionRecord = {
    id: "a".repeat(32),
    provider: "codex",
    title: "Cross runtime",
    cwd: "/ws/demo",
    archived: false,
    reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
  };
  expect(
    sameReference(
      {
        pane_id: "hc:t1",
        agent_session: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
      },
      codexRecord,
    ),
  ).toBe(true);
  expect(
    sameReference(
      {
        pane_id: `codex:${thread}`,
        agent_session: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
      },
      codexRecord,
    ),
  ).toBe(true);

  // Managed harnesses remain strictly bound to kite:harness
  expect(
    sameReference(
      {
        agent_session: {
          source: "hc:antigravity",
          agent: "antigravity",
          kind: "id",
          value: thread,
        },
      },
      {
        ...codexRecord,
        provider: "antigravity",
        reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
      },
    ),
  ).toBe(false);

  // Reconciling a Core terminal keeps the native thread source
  const hcAgent: ObjectValue = {
    terminal_id: "hc:t1",
    pane_id: "hc:t1",
    agent: "codex",
    agent_status: "working",
    interactive_ready: true,
    agent_session: { source: "kite:codex", agent: "codex", kind: "id", value: "stale-thread" },
  };
  const [reconciled] = await reconcileAgentSessions([hcAgent], async () => [thread]);
  expect(reconciled?.agent_session).toEqual({
    source: "kite:codex",
    agent: "codex",
    kind: "id",
    value: thread,
  });
});

test("Core launches the owner with its PTY shell, direct Codex remains shell-free", () => {
  const launch = ["codex", "app-server", "--listen", "unix:///private/test.sock"];
  const savedExecHarness = process.env.KITE_NODE_EXEC_HARNESS;
  const savedNodeBin = process.env.KITE_NODE_BIN;
  const fakeNode = join(root, "fake-kite-node-codex");
  writeFileSync(fakeNode, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  try {
    delete process.env.KITE_NODE_EXEC_HARNESS;
    for (const [pane, bin] of [
      ["hc:t5", "/opt/kite/herdr-core"],
      ["hc:t9", "/usr/local/bin/hc"],
    ] as const) {
      expect(budgetedCodexCommand(pane, bin, launch).slice(2)).toEqual([
        "resources",
        "exec-agent",
        "--pane",
        pane,
        "--terminal-path",
        bin,
        "--",
        ...launch,
      ]);
    }
    const direct = "codex:11111111-2222-3333-4444-555555555555";
    expect(budgetedCodexCommand(direct, "none", launch).slice(2)).toEqual([
      "resources",
      "exec-harness",
      "--pane",
      direct,
      "--",
      ...launch,
    ]);
    expect(budgetedCodexCommand(direct, "none", launch, { delegateScope: true }).slice(2)).toEqual([
      "resources",
      "exec-harness",
      "--pane",
      direct,
      "--delegate",
      "--",
      ...launch,
    ]);

    if (process.platform === "linux") {
      process.env.KITE_NODE_EXEC_HARNESS = "1";
      process.env.KITE_NODE_BIN = fakeNode;
      expect(budgetedCodexCommand(direct, "none", launch, { delegateScope: true })).toEqual([
        fakeNode,
        "exec-harness",
        "--pane",
        direct,
        "--delegate",
        "--",
        ...launch,
      ]);
      expect(budgetedCodexCommand("hc:t5", "/opt/kite/herdr-core", launch).slice(2)).toEqual([
        "resources",
        "exec-agent",
        "--pane",
        "hc:t5",
        "--terminal-path",
        "/opt/kite/herdr-core",
        "--",
        ...launch,
      ]);
    }
  } finally {
    if (savedExecHarness === undefined) delete process.env.KITE_NODE_EXEC_HARNESS;
    else process.env.KITE_NODE_EXEC_HARNESS = savedExecHarness;
    if (savedNodeBin === undefined) delete process.env.KITE_NODE_BIN;
    else process.env.KITE_NODE_BIN = savedNodeBin;
  }
});

function createDirectCodexEnv(
  name: string,
  options: { hcRunFails?: boolean; idleShellPane?: string } = {},
) {
  const dir = mkdtempSync(join(root, name));
  const binDir = join(dir, "bin");
  const codexHome = join(dir, ".codex");
  mkdirSync(binDir, { recursive: true });
  mkdirSync(join(codexHome, "sessions", "2026", "12", "19"), { recursive: true });

  const rpcLog = join(dir, "codex-rpc.jsonl");
  const hcLog = join(dir, "hc-calls.jsonl");
  const serverPidFile = join(dir, "codex-server.pid");
  const createdThread = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";

  const fakeCodex = join(binDir, "codex");
  writeFileSync(
    fakeCodex,
    `#!${process.execPath}
import { appendFileSync, chmodSync, writeFileSync } from "node:fs";
const args = process.argv.slice(2);
if (args[0] === "--version") {
  console.log("codex-cli 0.170.0");
  process.exit(0);
}
if (args.includes("app-server")) {
  process.umask(0o077);
  const listenIdx = args.indexOf("--listen");
  const listen = listenIdx >= 0 ? args[listenIdx + 1] : "";
  const unixPath = listen.replace(/^unix:\\/\\//, "");
  writeFileSync(${JSON.stringify(serverPidFile)}, String(process.pid));
  const loaded = new Set<string>();
  const server = Bun.serve({
    unix: unixPath,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw));
        appendFileSync(${JSON.stringify(rpcLog)}, JSON.stringify(msg) + "\\n");
        if (!msg.id) return;
        let result: unknown = {};
        if (msg.method === "initialize") {
          result = { userAgent: "fake-codex/1.0" };
        } else if (msg.method === "thread/start") {
          loaded.add(${JSON.stringify(createdThread)});
          result = { thread: { id: ${JSON.stringify(createdThread)}, status: { type: "idle" } } };
        } else if (msg.method === "thread/name/set") {
          const tid = msg.params?.threadId;
          if (typeof tid === "string") {
            writeFileSync(
              ${JSON.stringify(join(codexHome, "sessions", "2026", "12", "19"))} + "/rollout-2026-" + tid + ".jsonl",
              "{}\\n",
            );
          }
          result = {};
        } else if (msg.method === "thread/resume") {
          const tid = msg.params?.threadId;
          if (typeof tid === "string") loaded.add(tid);
          result = { thread: { id: tid, status: { type: "idle" } } };
        } else if (msg.method === "thread/loaded/list") {
          result = { data: [...loaded] };
        } else if (msg.method === "thread/read") {
          const tid = msg.params?.threadId;
          const rolloutPath = ${JSON.stringify(join(codexHome, "sessions", "2026", "12", "19"))} + "/rollout-2026-" + String(tid) + ".jsonl";
          result = { thread: { id: tid, path: rolloutPath, status: { type: "idle" } } };
        }
        ws.send(JSON.stringify({ id: msg.id, result }));
      },
    },
  });
  chmodSync(unixPath, 0o600);
  process.on("SIGTERM", () => {
    server.stop(true);
    process.exit(0);
  });
  setInterval(() => {}, 1000);
} else {
  process.exit(0);
}
`,
    { mode: 0o700 },
  );

  const fakeHc = join(binDir, "herdr-core");
  writeFileSync(
    fakeHc,
    `#!${process.execPath}
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
const args = process.argv.slice(2);
const stateFile = ${JSON.stringify(join(dir, "hc-state.json"))};
const loadState = () => existsSync(stateFile) ? JSON.parse(readFileSync(stateFile, "utf8")) : { labels: {}, sent: false };
const saveState = (s: unknown) => writeFileSync(stateFile, JSON.stringify(s));
appendFileSync(${JSON.stringify(hcLog)}, JSON.stringify(args) + "\\n");
if (args[0] === "--version") {
  console.log("hc 0.1.23");
  process.exit(0);
}
if (args[0] === "run") {
  if (${Boolean(options.hcRunFails)}) {
    console.error(JSON.stringify({ error: { kind: "spawn_failed", message: "simulated hc run failure" } }));
    process.exit(1);
  }
  console.log(JSON.stringify({ address: "t7", workspace_id: "hc", pid: process.pid }));
  process.exit(0);
}
if (args[0] === "kill") {
  process.exit(0);
}
if (args[0] === "ls") {
  const st = loadState();
  const idleRaw = ${JSON.stringify(options.idleShellPane ? options.idleShellPane.replace(/^hc:/, "") : "")};
  const terminals = [];
  if (idleRaw) {
    terminals.push({
      address: idleRaw,
      name: "reusable-shell",
      cwd: ${JSON.stringify(dir)},
      state: "live",
      turn: 1,
      labels: st.labels,
      foreground: st.sent
        ? { pid: 9999, pgid: 9999, name: "codex" }
        : { pid: 8888, pgid: 8888, name: "sh" },
    });
  }
  console.log(JSON.stringify({ hidden_finished: 0, terminals }));
  process.exit(0);
}
if (args[0] === "get") {
  const raw = args[1];
  const st = loadState();
  const idleRaw = ${JSON.stringify(options.idleShellPane ? options.idleShellPane.replace(/^hc:/, "") : "")};
  if (idleRaw && raw === idleRaw) {
    console.log(JSON.stringify({
      address: raw,
      name: "reusable-shell",
      cwd: ${JSON.stringify(dir)},
      state: "live",
      pid: 8888,
      argv: ["/bin/sh"],
      labels: { kite_record: "d".repeat(32), ...st.labels },
      foreground: st.sent
        ? { pid: 9999, pgid: 9999, name: "codex" }
        : { pid: 8888, pgid: 8888, name: "sh" },
    }));
    process.exit(0);
  }
  console.error(JSON.stringify({ error: { kind: "not_found", message: "not_found" } }));
  process.exit(3);
}
if (args[0] === "send") {
  const st = loadState();
  st.sent = true;
  saveState(st);
  console.log(JSON.stringify({ ok: true }));
  process.exit(0);
}
if (args[0] === "connect") {
  const req = JSON.parse(await Bun.stdin.text());
  appendFileSync(${JSON.stringify(hcLog)}, JSON.stringify(["rpc", req.method, req.params]) + "\\n");
  const st = loadState();
  if (req.method === "terminal.list") {
    const idleRaw = ${JSON.stringify(options.idleShellPane ? options.idleShellPane.replace(/^hc:/, "") : "")};
    const terminals = [];
    if (idleRaw) {
      terminals.push({
        address: idleRaw,
        name: "reusable-shell",
        cwd: ${JSON.stringify(dir)},
        state: "live",
        turn: 1,
        labels: st.labels,
        foreground: st.sent
          ? { pid: 9999, pgid: 9999, name: "codex" }
          : { pid: 8888, pgid: 8888, name: "sh" },
      });
    }
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: { terminals } }));
    process.exit(0);
  }
  if (req.method === "terminal.get") {
    const raw = req.params?.terminal;
    const idleRaw = ${JSON.stringify(options.idleShellPane ? options.idleShellPane.replace(/^hc:/, "") : "")};
    if (idleRaw && raw === idleRaw) {
      console.log(JSON.stringify({
        id: req.id,
        jsonrpc: "2.0",
        result: {
          address: raw,
          name: "reusable-shell",
          cwd: ${JSON.stringify(dir)},
          state: "live",
          pid: 8888,
          argv: ["/bin/sh"],
          labels: { kite_record: "d".repeat(32), ...st.labels },
          foreground: st.sent
            ? { pid: 9999, pgid: 9999, name: "codex" }
            : { pid: 8888, pgid: 8888, name: "sh" },
        },
      }));
      process.exit(0);
    }
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", error: { code: -32004, message: "not_found" } }));
    process.exit(0);
  }
  if (req.method === "terminal.label") {
    st.labels = { ...st.labels, ...(req.params?.labels ?? {}) };
    saveState(st);
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: { address: req.params?.terminal, labels: st.labels } }));
    process.exit(0);
  }
}
process.exit(0);
`,
    { mode: 0o700 },
  );

  return { dir, binDir, codexHome, fakeCodex, fakeHc, rpcLog, hcLog, serverPidFile, createdThread };
}

async function withDirectEnv<T>(
  envDir: ReturnType<typeof createDirectCodexEnv>,
  fn: () => Promise<T>,
): Promise<T> {
  const saved = {
    HOME: process.env.HOME,
    XDG_RUNTIME_DIR: process.env.XDG_RUNTIME_DIR,
    CODEX_HOME: process.env.CODEX_HOME,
    PATH: process.env.PATH,
    KITE_AGENT_RESOURCE_CONTROL: process.env.KITE_AGENT_RESOURCE_CONTROL,
  };
  const runtimeDir = join(envDir.dir, "run");
  mkdirSync(runtimeDir, { recursive: true, mode: 0o700 });
  process.env.HOME = envDir.dir;
  process.env.XDG_RUNTIME_DIR = runtimeDir;
  process.env.CODEX_HOME = envDir.codexHome;
  process.env.PATH = `${envDir.binDir}:${saved.PATH ?? ""}`;
  process.env.KITE_AGENT_RESOURCE_CONTROL = "0";
  try {
    return await fn();
  } finally {
    if (existsSync(envDir.serverPidFile)) {
      const pid = Number(readFileSync(envDir.serverPidFile, "utf8").trim());
      if (Number.isSafeInteger(pid) && pid > 1) {
        try {
          process.kill(pid, "SIGTERM");
        } catch {
          /* already exited */
        }
      }
    }
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
}

test("sessionOpen direct Core Codex launches new and archived sessions without shell send or agent.list poll", async () => {
  const envDir = createDirectCodexEnv("direct-open-");
  await withDirectEnv(envDir, async () => {
    const newId = "1".repeat(32);
    await catalogWrite({
      revision: 0,
      sessions: [
        {
          id: newId,
          provider: "codex",
          title: "Fresh Direct Session",
          cwd: envDir.dir,
          archived: false,
          reference: null,
        },
      ],
    });
    const opened = object(await sessionOpen(newId, envDir.fakeHc));
    expect(opened.agent).toMatchObject({
      pane_id: "hc:t7",
      terminal_id: "hc:t7",
      agent: "codex",
      launch_pending: false,
      interactive_ready: true,
      agent_session: {
        source: "kite:codex",
        agent: "codex",
        kind: "id",
        value: envDir.createdThread,
      },
      runtime: { backend: "herdr_core", handle: "t7", owner_id: envDir.createdThread },
    });
    expect(opened.record).toMatchObject({
      id: newId,
      archived: false,
      pane_id: "hc:t7",
      reference: { value: envDir.createdThread },
    });
    expect(typeof opened.revision).toBe("number");
    expect(existsSync(registryPath("hc:t7"))).toBe(true);
    const hcCalls = readFileSync(envDir.hcLog, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as unknown[]);
    // Direct launch invokes `hc run --bg ... -- codex --remote` with ZERO `ls` or `terminal.send`.
    expect(hcCalls.some((c) => c[0] === "run")).toBe(true);
    expect(hcCalls.some((c) => c[0] === "ls")).toBe(false);
    expect(hcCalls.some((c) => c[1] === "terminal.send")).toBe(false);

    // Stop the first server cleanly before testing archived reopen with thread/resume preloading.
    const firstOwner = readRegistry("hc:t7");
    process.kill(firstOwner.pid, "SIGTERM");
    for (let i = 0; i < 40 && live(firstOwner.pid, firstOwner.start_ticks); i++)
      await Bun.sleep(15);

    const archivedId = "2".repeat(32);
    const savedThread = "22222222-3333-4444-8555-666666666666";
    writeFileSync(
      join(envDir.codexHome, "sessions", "2026", "12", "19", `rollout-2026-${savedThread}.jsonl`),
      "{}\n",
    );
    const cat = await catalogRead();
    await catalogWrite({
      ...cat,
      sessions: [
        ...cat.sessions,
        {
          id: archivedId,
          provider: "codex",
          title: "Archived Session",
          cwd: envDir.dir,
          archived: true,
          pane_id: "",
          terminal_id: "",
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: savedThread },
        },
      ],
    });
    writeFileSync(envDir.rpcLog, "");
    const reopened = object(await sessionOpen(archivedId, envDir.fakeHc));
    expect(reopened.record).toMatchObject({
      id: archivedId,
      archived: false,
      pane_id: "hc:t7",
      reference: { value: savedThread },
    });
    const rpcs = readFileSync(envDir.rpcLog, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as { method?: string; params?: ObjectValue });
    const resumeCall = rpcs.find((r) => r.method === "thread/resume");
    // Invariant: thread/resume preload MUST pass only `{ threadId, excludeTurns: true }`.
    expect(resumeCall?.params).toEqual({ threadId: savedThread, excludeTurns: true });
  });
});

test("sessionOpen rolls back fresh Codex owner on hc run failure but preserves reused owners", async () => {
  const envDir = createDirectCodexEnv("direct-rollback-", { hcRunFails: true });
  await withDirectEnv(envDir, async () => {
    const freshId = "3".repeat(32);
    await catalogWrite({
      revision: 0,
      sessions: [
        {
          id: freshId,
          provider: "codex",
          title: "Fresh Failing Launch",
          cwd: envDir.dir,
          archived: false,
          reference: null,
        },
      ],
    });
    await expect(sessionOpen(freshId, envDir.fakeHc)).rejects.toThrow("simulated hc run failure");
    const spawnedPid = Number(readFileSync(envDir.serverPidFile, "utf8").trim());
    let exited = false;
    for (let i = 0; i < 40; i++) {
      if (!startTicks(spawnedPid)) {
        exited = true;
        break;
      }
      await Bun.sleep(20);
    }
    expect(exited).toBe(true);
    expect(existsSync(registryPath("hc:t7"))).toBe(false);

    // Now simulate a pre-existing live owner on `hc:t3` that should NOT be killed on hc run failure.
    const reusedSocket = join(envDir.dir, "run", "reused.sock");
    const reusedThread = "33333333-4444-4555-8666-777777777777";
    writeFileSync(
      join(envDir.codexHome, "sessions", "2026", "12", "19", `rollout-2026-${reusedThread}.jsonl`),
      "{}\n",
    );
    const reusedProc = Bun.spawn(
      [envDir.fakeCodex, "app-server", "--listen", `unix://${reusedSocket}`],
      { stdout: "ignore", stderr: "ignore" },
    );
    try {
      for (let i = 0; i < 40 && !existsSync(reusedSocket); i++) await Bun.sleep(20);
      chmodSync(reusedSocket, 0o600);
      const reusedTicks = startTicks(reusedProc.pid) ?? "";
      expect(reusedTicks).toBeTruthy();
      writeFileSync(
        registryPath("hc:t3"),
        JSON.stringify({
          protocol: 1,
          pane: "hc:t3",
          pid: reusedProc.pid,
          start_ticks: reusedTicks,
          socket: reusedSocket,
          last_open_ms: Date.now(),
        }),
      );
      const reusedId = "4".repeat(32);
      const cat = await catalogRead();
      await catalogWrite({
        ...cat,
        sessions: [
          ...cat.sessions,
          {
            id: reusedId,
            provider: "codex",
            title: "Reused Owner",
            cwd: envDir.dir,
            archived: false,
            pane_id: "hc:t3",
            terminal_id: "",
            reference: { source: "kite:codex", agent: "codex", kind: "id", value: reusedThread },
          },
        ],
      });
      await expect(sessionOpen(reusedId, envDir.fakeHc)).rejects.toThrow(
        "simulated hc run failure",
      );
      // Reused owner MUST remain alive and registered at its original pane.
      expect(live(reusedProc.pid, reusedTicks)).toBe(true);
      expect(existsSync(registryPath("hc:t3"))).toBe(true);
    } finally {
      reusedProc.kill("SIGTERM");
      await reusedProc.exited;
    }
  });
});

test("sessionOpen reuses an existing idle shell pane instead of creating a new terminal", async () => {
  const envDir = createDirectCodexEnv("direct-idle-reuse-", { idleShellPane: "hc:t8" });
  await withDirectEnv(envDir, async () => {
    const id = "d".repeat(32);
    await catalogWrite({
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "Idle Shell Reuse",
          cwd: envDir.dir,
          archived: false,
          pane_id: "hc:t8",
          terminal_id: "",
          reference: null,
        },
      ],
    });
    const opened = object(await sessionOpen(id, envDir.fakeHc));
    expect(opened.agent).toMatchObject({
      pane_id: "hc:t8",
      agent: "codex",
      agent_session: { value: envDir.createdThread },
    });
    const hcCalls = readFileSync(envDir.hcLog, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as unknown[]);
    // Idle-shell reuse sends into the existing pane via `hc send` and never invokes `hc run`.
    expect(hcCalls.some((c) => c[0] === "run")).toBe(false);
    expect(hcCalls.some((c) => c[0] === "send")).toBe(true);
  });
});

test("sessionOpen in direct none mode rolls back fresh owner if unpersisted thread check fails", async () => {
  const envDir = createDirectCodexEnv("direct-none-rollback-");
  // Override fake codex so thread/loaded/list reports the missing thread as still loaded.
  const missingThread = "99999999-aaaa-4bbb-8ccc-dddddddddddd";
  writeFileSync(
    envDir.fakeCodex,
    `#!${process.execPath}
import { chmodSync, writeFileSync } from "node:fs";
const args = process.argv.slice(2);
if (args[0] === "--version") {
  console.log("codex-cli 0.170.0");
  process.exit(0);
}
if (args.includes("app-server")) {
  process.umask(0o077);
  const listenIdx = args.indexOf("--listen");
  const unixPath = (listenIdx >= 0 ? args[listenIdx + 1] : "").replace(/^unix:\\/\\//, "");
  writeFileSync(${JSON.stringify(envDir.serverPidFile)}, String(process.pid));
  const server = Bun.serve({
    unix: unixPath,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw));
        if (!msg.id) return;
        const result =
          msg.method === "initialize"
            ? { userAgent: "fake-codex/1.0" }
            : msg.method === "thread/loaded/list"
              ? { data: [${JSON.stringify(missingThread)}] }
              : {};
        ws.send(JSON.stringify({ id: msg.id, result }));
      },
    },
  });
  chmodSync(unixPath, 0o600);
  process.on("SIGTERM", () => {
    server.stop(true);
    process.exit(0);
  });
  setInterval(() => {}, 1000);
}
`,
    { mode: 0o700 },
  );
  await withDirectEnv(envDir, async () => {
    const id = "7".repeat(32);
    const directPane = `codex:${missingThread}`;
    await catalogWrite({
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "Unpersisted Direct Failure",
          cwd: envDir.dir,
          archived: false,
          pane_id: directPane,
          terminal_id: directPane,
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: missingThread },
        },
      ],
    });
    await expect(sessionOpen(id, "none")).rejects.toThrow("unpersisted session is still loaded");
    const spawnedPid = Number(readFileSync(envDir.serverPidFile, "utf8").trim());
    let exited = false;
    for (let i = 0; i < 40; i++) {
      if (!startTicks(spawnedPid)) {
        exited = true;
        break;
      }
      await Bun.sleep(20);
    }
    expect(exited).toBe(true);
    expect(existsSync(registryPath(directPane))).toBe(false);
  });
});

test("sessionCreateOpen atomically creates draft, opens session, and retains draft if open fails", async () => {
  const envDir = createDirectCodexEnv("create-open-");
  await withDirectEnv(envDir, async () => {
    const id = "8".repeat(32);
    const opened = object(
      await sessionCreateOpen(
        {
          id,
          provider: "codex",
          title: "",
          cwd: envDir.dir,
          handoff: {
            from_session_id: "9".repeat(32),
            from_provider: "codex",
            from_title: "Parent",
            handed_off_at_ms: 0,
          },
        },
        envDir.fakeHc,
      ),
    );
    expect(opened.agent).toMatchObject({
      pane_id: "hc:t7",
      agent: "codex",
      agent_session: { value: envDir.createdThread },
    });
    expect(opened.record).toMatchObject({
      id,
      provider: "codex",
      automatic_title: true,
      archived: false,
      pane_id: "hc:t7",
      reference: { value: envDir.createdThread },
    });
    expect(typeof opened.revision).toBe("number");
    const cat = await catalogRead();
    expect(cat.sessions).toHaveLength(1);
    expect(cat.sessions[0]?.handoff?.handed_off_at_ms).toBeGreaterThan(0);

    // Validation failures reject before writing to catalog.
    await expect(
      sessionCreateOpen({ id: "bad", provider: "codex", title: "" }, "none"),
    ).rejects.toThrow("invalid session ID");
    await expect(
      sessionCreateOpen(
        { id: "a".repeat(32), provider: "codex", title: "", cwd: "relative" },
        "none",
      ),
    ).rejects.toThrow("invalid session parameters");
    await expect(
      sessionCreateOpen({ id: "a".repeat(32), provider: "codex", title: "中".repeat(171) }, "none"),
    ).rejects.toThrow("invalid session parameters");
    await expect(
      sessionCreateOpen(
        { id: "a".repeat(32), provider: "codex", title: "", cwd: `/${"中".repeat(1366)}` },
        "none",
      ),
    ).rejects.toThrow("invalid session parameters");

    // Existing cross-provider or archived session with the same ID must be rejected.
    await expect(
      sessionCreateOpen(
        { id, provider: "antigravity", title: "Mismatch", cwd: envDir.dir },
        "none",
      ),
    ).rejects.toThrow("session ID already exists");
    const archivedId = "b".repeat(32);
    const currentCatalog = await catalogRead();
    await catalogWrite({
      revision: currentCatalog.revision,
      sessions: [
        ...currentCatalog.sessions,
        {
          id: archivedId,
          provider: "codex",
          title: "Archived Session",
          cwd: envDir.dir,
          archived: true,
          reference: null,
        },
      ],
    });
    await expect(
      sessionCreateOpen(
        { id: archivedId, provider: "codex", title: "Should Not Unarchive", cwd: envDir.dir },
        envDir.fakeHc,
      ),
    ).rejects.toThrow("session ID already exists");
    expect((await catalogRead()).sessions.find((r) => r.id === archivedId)?.archived).toBe(true);

    // Idempotent retry on an existing active same-provider session succeeds.
    const retried = object(
      await sessionCreateOpen({ id, provider: "codex", title: "", cwd: envDir.dir }, envDir.fakeHc),
    );
    expect(retried.record).toMatchObject({ id, provider: "codex", archived: false });
  });

  // If sessionOpen fails after draft creation, the draft row MUST persist for retry/FailureCode::AgentStart.
  const failingEnv = createDirectCodexEnv("create-open-fail-", { hcRunFails: true });
  await withDirectEnv(failingEnv, async () => {
    const failId = "c".repeat(32);
    await expect(
      sessionCreateOpen(
        { id: failId, provider: "codex", title: "Draft Kept", cwd: failingEnv.dir },
        failingEnv.fakeHc,
      ),
    ).rejects.toThrow("simulated hc run failure");
    const saved = (await catalogRead()).sessions.find((r) => r.id === failId);
    expect(saved).toMatchObject({
      id: failId,
      provider: "codex",
      title: "Draft Kept",
      automatic_title: false,
      archived: false,
    });
  });
});

test("codexMcpThread rejects multiple loaded threads for both same-root and different-root hierarchies", async () => {
  const caseDir = mkdtempSync(join(root, "mcp-unique-"));
  const socketPath = join(caseDir, "owner.sock");
  const rootId = "11111111-1111-4111-8111-111111111111";
  const childId = "22222222-2222-4222-8222-222222222222";
  const otherId = "33333333-3333-4333-8333-333333333333";

  let loadedThreads: string[] = [rootId];
  const server = Bun.serve({
    unix: socketPath,
    fetch(req, srv) {
      return srv.upgrade(req) ? undefined : new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, data) {
        const msg = object(JSON.parse(String(data)));
        if (msg.method === "initialize") {
          ws.send(JSON.stringify({ id: msg.id, result: { userAgent: "codex-fixture" } }));
        } else if (msg.method === "thread/loaded/list") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { data: loadedThreads, nextCursor: null },
            }),
          );
        } else if (msg.method === "thread/read") {
          const tid = String(object(msg.params).threadId);
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: {
                thread: tid === childId ? { id: tid, parentThreadId: rootId } : { id: tid },
              },
            }),
          );
        }
      },
    },
  });
  chmodSync(socketPath, 0o600);

  // Spawn a child whose argv mirrors `codex app-server --listen unix://<socket>`
  // so processArgv(process.ppid) verifies ownership authentically.
  const childScript = join(caseDir, "mcp-probe.ts");
  writeFileSync(
    childScript,
    `import { codexMcpThread } from ${JSON.stringify(join(import.meta.dir, "../src/codex.ts"))};
try {
  const id = await codexMcpThread(${JSON.stringify(socketPath)});
  console.log(JSON.stringify({ ok: true, id }));
} catch (error) {
  console.log(JSON.stringify({ ok: false, error: error instanceof Error ? error.message : String(error) }));
}
`,
  );
  const parentScript = join(caseDir, "fake-app-server.ts");
  writeFileSync(
    parentScript,
    `const proc = Bun.spawn([process.execPath, ${JSON.stringify(childScript)}], { stdout: "pipe", stderr: "pipe" });
const [out, code] = await Promise.all([new Response(proc.stdout).text(), proc.exited]);
process.stdout.write(out);
process.exit(code);
`,
  );

  const probe = async () => {
    const proc = Bun.spawn(
      [process.execPath, parentScript, "app-server", "--listen", `unix://${socketPath}`],
      { stdout: "pipe", stderr: "pipe" },
    );
    const [out, code] = await Promise.all([new Response(proc.stdout).text(), proc.exited]);
    expect(code).toBe(0);
    return JSON.parse(out) as { ok: boolean; id?: string; error?: string };
  };

  try {
    // 1. Single unique loaded thread succeeds.
    loadedThreads = [rootId];
    expect(await probe()).toEqual({ ok: true, id: rootId });

    // 2. Same-root parent + child loaded together MUST be rejected.
    loadedThreads = [rootId, childId];
    expect(await probe()).toMatchObject({
      ok: false,
      error: "Expected one loaded Codex MCP thread",
    });

    // 3. Different-root threads loaded together MUST be rejected.
    loadedThreads = [rootId, otherId];
    expect(await probe()).toMatchObject({
      ok: false,
      error: "Expected one loaded Codex MCP thread",
    });

    // 4. Zero loaded threads MUST be rejected.
    loadedThreads = [];
    expect(await probe()).toMatchObject({
      ok: false,
      error: "Expected one loaded Codex MCP thread",
    });
  } finally {
    server.stop(true);
  }
});
