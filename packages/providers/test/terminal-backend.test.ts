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
import { sha256, startTicks } from "@kite/runtime";
import {
  catalogRead,
  catalogRoot,
  catalogWrite,
  markSessionDeleted,
  registryKey,
  sessionDeleted,
  stateDir,
} from "../src/catalog";
import { sessionOpen } from "../src/codex";
import {
  detectTerminalBackend,
  isCodexForegroundProcess,
  isIdleShellProcessInfo,
  isValidOwnerHandle,
  launchCoreCodexTerminal,
  normalizeRuntimeAttachment,
  probeHerdrCoreVersion,
  rawTerminalRequest,
  resolveTerminalForeground,
} from "../src/terminal-backend";

const root = mkdtempSync(join(tmpdir(), "kite-terminal-backend-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));

function makeHcFixture(name = "herdr-core"): { binary: string; logFile: string } {
  const dir = mkdtempSync(join(root, "hc-"));
  const binary = join(dir, name);
  const logFile = join(dir, "calls.jsonl");
  writeFileSync(
    binary,
    `#!${process.execPath}
import { appendFileSync } from "node:fs";
const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
if (args[0] === "--version") {
  console.log("hc 0.1.23");
  process.exit(0);
}
if (args[0] === "ls" && args[1] === "--json") {
  console.log(JSON.stringify({
    hidden_finished: 0,
    terminals: [
      {
        address: "t1",
        name: "codex-work",
        cwd: "/ws/demo",
        agent: "bash",
        state: "live",
        turn: 7
      },
      {
        address: "t2",
        name: "plain-shell",
        cwd: "/ws/demo",
        agent: "bash",
        state: "live",
        turn: 0
      },
      {
        address: "t9",
        name: "done-shell",
        cwd: "/ws/demo",
        agent: "bash",
        state: "finished",
        turn: 2
      }
    ]
  }));
  process.exit(0);
}
if (args[0] === "get" && args[2] === "--json") {
  if (args[1] === "missing") {
    console.error(JSON.stringify({ error: { kind: "not_found", message: 'no terminal "missing"' } }));
    process.exit(3);
  }
  if (args[1] === "t1") {
    console.log(JSON.stringify({
      address: "t1",
      pid: 4242,
      argv: ["/bin/bash"],
      cwd: "/ws/demo",
      state: "live",
      status: { app: "codex", state: "blocked" },
      labels: { kite_agent: "codex", kite_session_id: "11111111-2222-3333-4444-555555555555" },
      foreground: { pid: 4243, name: "codex", argv: ["codex", "--remote", "unix:///tmp/c.sock"], cwd: "/ws/demo" },
      turn: 7
    }));
    process.exit(0);
  }
  console.log(JSON.stringify({
    address: args[1],
    pid: 4242,
    argv: ["/bin/bash"],
    cwd: "/ws/demo",
    state: "live",
    status: null,
    labels: {},
    foreground: { pid: 4242, name: "bash", argv: ["/bin/bash"], cwd: "/ws/demo" },
    turn: 0
  }));
  process.exit(0);
}
if (args[0] === "run" && args.includes("--bg") && args.includes("--no-parent") && args.includes("--json")) {
  const nameIdx = args.indexOf("--name");
  if (nameIdx >= 0 && args[nameIdx + 1] === "taken-name") {
    console.error(JSON.stringify({ error: { kind: "name_taken", message: 'name "taken-name" already in use' } }));
    process.exit(1);
  }
  console.log(JSON.stringify({
    address: nameIdx >= 0 ? "t3" : "t4",
    agent: "bash",
    cwd: "/ws/demo",
    name: nameIdx >= 0 ? args[nameIdx + 1] : null,
    state: "live",
    turn: 0
  }));
  process.exit(0);
}
if (args[0] === "send" && args[1] === "--json" && args[3] === "--") {
  console.log(JSON.stringify({ started: null, status: null, turn: 0 }));
  process.exit(0);
}
if (args[0] === "label") {
  console.log(JSON.stringify({ address: args[1], labels: {} }));
  process.exit(0);
}
console.error("unrecognized subcommand: " + JSON.stringify(args));
process.exit(2);
`,
  );
  chmodSync(binary, 0o700);
  return { binary, logFile };
}

test("detects backend kind (hc and herdr-core) and validates owner handles + runtime attachments", () => {
  expect(detectTerminalBackend("none")).toBe("none");
  expect(detectTerminalBackend("")).toBe("none");
  expect(detectTerminalBackend(undefined)).toBe("none");
  expect(detectTerminalBackend("/usr/local/bin/hc")).toBe("herdr_core");
  expect(detectTerminalBackend("/home/user/.local/bin/herdr-core")).toBe("herdr_core");
  expect(detectTerminalBackend("/usr/local/bin/herdr")).toBe("none");

  expect(isValidOwnerHandle("w1:p1")).toBe(false);
  expect(isValidOwnerHandle("hc:t1")).toBe(true);
  expect(isValidOwnerHandle("codex:11111111-2222-3333-4444-555555555555")).toBe(true);
  expect(isValidOwnerHandle("../bad")).toBe(false);
  expect(isValidOwnerHandle("codex:not-a-uuid")).toBe(false);

  expect(
    normalizeRuntimeAttachment({
      backend: "herdr_core",
      handle: "t1",
      workspace_id: "hc",
      owner_id: "owner-1",
    }),
  ).toEqual({
    backend: "herdr_core",
    handle: "t1",
    workspace_id: "hc",
    owner_id: "owner-1",
  });
  expect(() => normalizeRuntimeAttachment({ backend: "unknown", handle: "t1" })).toThrow();
  for (const backend of ["herdr_core", "direct", "kite_harness"]) {
    expect(() => normalizeRuntimeAttachment({ backend, handle: "w1:p1" })).toThrow();
  }
});

test("Herdr-free none mode degrades gracefully without spawning a binary", async () => {
  expect(await rawTerminalRequest("none", { id: "r1", method: "agent.list", params: {} })).toEqual({
    id: "r1",
    result: { agents: [] },
  });
  const missing = await rawTerminalRequest("", {
    id: "r2",
    method: "pane.process_info",
    params: { pane_id: "hc:t1" },
  });
  expect((missing.error as Record<string, unknown>).code).toBe("not_found");
});

test("herdr-core 0.1.23 adapter uses ls/get/run/send(--)/label and normalizes address, status, and plain shells", async () => {
  const { binary, logFile } = makeHcFixture("herdr-core");
  expect(await probeHerdrCoreVersion(binary)).toBe("hc 0.1.23");

  const list = await rawTerminalRequest(binary, { id: "1", method: "agent.list", params: {} });
  const agents = (list.result as Record<string, unknown>).agents as Record<string, unknown>[];
  expect(agents).toHaveLength(3);
  // Real `hc ls` omits labels/foreground/object status; agent.list enriches via `hc get <addr> --json`
  expect(agents[0]).toMatchObject({
    terminal_id: "hc:t1",
    pane_id: "hc:t1",
    agent: "codex",
    agent_status: "blocked",
    interactive_ready: true,
    revision: 7,
    cwd: "/ws/demo",
    agent_session: {
      source: "kite:codex",
      agent: "codex",
      kind: "id",
      value: "11111111-2222-3333-4444-555555555555",
    },
    runtime: {
      backend: "herdr_core",
      handle: "t1",
      workspace_id: "hc",
    },
  });
  // Plain bash shell with state="live" & no OSC 7501 status must be agent=null, status="idle"
  expect(agents[1]).toMatchObject({
    terminal_id: "hc:t2",
    agent: null,
    agent_status: "idle",
    interactive_ready: true,
  });
  // Finished terminal must have status="done" and interactive_ready=false
  expect(agents[2]).toMatchObject({
    terminal_id: "hc:t9",
    agent: null,
    agent_status: "done",
    interactive_ready: false,
  });

  const proc = await rawTerminalRequest(binary, {
    id: "2",
    method: "pane.process_info",
    params: { pane_id: "hc:t2" },
  });
  expect((proc.result as Record<string, unknown>).process_info).toMatchObject({
    shell_pid: 4242,
    foreground_process_group_id: 4242,
    cwd: "/ws/demo",
  });

  const notFound = await rawTerminalRequest(binary, {
    id: "3",
    method: "pane.process_info",
    params: { pane_id: "hc:missing" },
  });
  expect((notFound.error as Record<string, unknown>).code).toBe("not_found");

  const created = await rawTerminalRequest(binary, {
    id: "4",
    method: "workspace.create",
    params: { cwd: "/ws/demo", label: "Kite Codex Session!" },
  });
  expect((created.result as Record<string, unknown>).root_pane).toEqual({
    pane_id: "hc:t3",
    terminal_id: "hc:t3",
  });

  // Duplicate `--name` (`name_taken`) retries cleanly without `--name`
  const retryUnnamed = await rawTerminalRequest(binary, {
    id: "4b",
    method: "workspace.create",
    params: { cwd: "/ws/demo", label: "taken-name" },
  });
  expect((retryUnnamed.result as Record<string, unknown>).root_pane).toEqual({
    pane_id: "hc:t4",
    terminal_id: "hc:t4",
  });

  const started = await rawTerminalRequest(binary, {
    id: "5",
    method: "agent.start",
    params: {
      pane_id: "hc:t3",
      name: "kite-codex-1234",
      kind: "codex",
      args: ["--remote", "unix:///tmp/a.sock"],
    },
  });
  expect((started.result as Record<string, unknown>).agent).toMatchObject({
    pane_id: "hc:t3",
    agent: "codex",
    runtime: { backend: "herdr_core", handle: "t3", workspace_id: "hc" },
  });

  const calls = readFileSync(logFile, "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l) as string[]);
  expect(calls.some((c) => c[0] === "ls" && c[1] === "--json")).toBe(true);
  expect(calls.some((c) => c[0] === "get" && c[1] === "t1" && c[2] === "--json")).toBe(true);
  expect(
    calls.some(
      (c) =>
        c[0] === "run" &&
        c.includes("--bg") &&
        c.includes("--no-parent") &&
        c.includes("--json") &&
        c.includes("kite-codex-session"),
    ),
  ).toBe(true);
  // Real `hc send` presses Enter itself and uses `--` separator; never send an extra `hc keys Enter`
  expect(
    calls.some((c) => c[0] === "send" && c[1] === "--json" && c[2] === "t3" && c[3] === "--"),
  ).toBe(true);
  expect(calls.some((c) => c[0] === "keys")).toBe(false);
});

test("catalog writes round-trip current attachments and honor saved deletion markers", async () => {
  const prevHome = process.env.HOME;
  process.env.HOME = mkdtempSync(join(root, "catalog-home-"));
  try {
    const thread = "22222222-3333-4444-5555-666666666666";
    const id = "b".repeat(32);
    const reference = { source: "kite:codex", agent: "codex", kind: "id", value: thread };
    const runtime = { backend: "herdr_core", handle: "t1", workspace_id: "hc", owner_id: thread };
    const record = { id, provider: "codex" as const, title: "Saved session", reference, runtime };
    await catalogWrite({ revision: 0, sessions: [record] });
    const catalog = await catalogRead();
    await catalogWrite({
      revision: catalog.revision,
      sessions: [{ ...catalog.sessions[0], id, provider: "codex", title: "Renamed" }],
    });
    expect((await catalogRead()).sessions[0]).toMatchObject({ title: "Renamed", runtime });

    const rediscovered = { ...record, id: "c".repeat(32) };
    const oldMarkers = join(catalogRoot(), "deleted-sessions");
    mkdirSync(oldMarkers);
    const oldKey = sha256(JSON.stringify(["herdr:codex", "codex", "id", thread]));
    writeFileSync(join(oldMarkers, `ref-${oldKey}`), "{}");
    expect(sessionDeleted(rediscovered)).toBe(true);
    expect((await catalogRead()).sessions).toHaveLength(0);
    rmSync(join(oldMarkers, `ref-${oldKey}`));

    markSessionDeleted(record);
    expect(sessionDeleted(rediscovered)).toBe(true);
  } finally {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
  }
});

test("owned terminals run the exact provider resolved by Node even with a different shell PATH", async () => {
  const dir = mkdtempSync(join(root, "node path-"));
  const core = join(dir, "herdr-core");
  const log = join(dir, "launch.json");
  const owner = "d".repeat(32);
  const provider = join(dir, "codex");
  const before = process.env.PATH;
  writeFileSync(provider, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  writeFileSync(
    core,
    `#!${process.execPath}
import {writeFileSync} from "node:fs";
const [cmd,...args] = process.argv.slice(2);
if(cmd === "connect"){
  const req=JSON.parse(await Bun.stdin.text());
  if(req.method!=="terminal.get")throw new Error("unexpected request");
  console.log(JSON.stringify({jsonrpc:"2.0",id:req.id,result:{labels:{kite_record:"${owner}"},state:"live",pid:42,foreground:{pid:42},argv:["/bin/sh"]}}));
}else if(cmd === "send"){
  writeFileSync(${JSON.stringify(log)},JSON.stringify(args));
  console.log("{}");
}else throw new Error("unexpected command");
`,
    { mode: 0o700 },
  );
  try {
    process.env.PATH = dir;
    await rawTerminalRequest(core, {
      method: "agent.start",
      params: {
        pane_id: "hc:t1",
        kind: "codex",
        kite_record: owner,
        args: ["--remote", "unix:///owned"],
        executable: "/untrusted",
      },
    });
    expect(JSON.parse(readFileSync(log, "utf8"))).toEqual([
      "--json",
      "t1",
      "--",
      `'${provider}' '--remote' 'unix:///owned'; exit`,
    ]);
  } finally {
    if (before === undefined) delete process.env.PATH;
    else process.env.PATH = before;
  }
});

test("Core native RPC lists every terminal and never replays lost input", async () => {
  const dir = mkdtempSync(join(root, "rpc-"));
  const binary = join(dir, "hc");
  const log = join(dir, "rpc.log");
  writeFileSync(
    binary,
    `#!${process.execPath}
import {appendFileSync} from 'node:fs';
const msg=JSON.parse(await Bun.stdin.text());
appendFileSync(${JSON.stringify(log)}, JSON.stringify(msg)+"\\n");
if(process.argv[2]!=="connect")process.exit(3);
const terminals=Array.from({length:70},(_,i)=>({address:"t"+i,state:"live",agent:"bash",pid:14,foreground:{name:i===69?"codex":"sh",pid:i===69?15:14},labels:{kite_agent:"codex",kite_session_id:"test"+i}}));
const result=msg.method==="terminal.list"?{terminals}:msg.method==="terminal.read"?{text:"visible"}:{};
console.log(JSON.stringify({id:msg.method==="terminal.send"?-1:msg.id,jsonrpc:"2.0",result}));
`,
    { mode: 0o700 },
  );
  const req = (method: string, params: Record<string, string | string[]>) =>
    rawTerminalRequest(binary, { id: "req", method, params });
  const list = await req("agent.list", {});
  expect(list.result).toMatchObject({ type: "agent_list" });
  const agents = (list.result as { agents: unknown[] }).agents;
  expect(agents).toHaveLength(70);
  expect(agents[0]).toMatchObject({ agent: null, agent_session: null });
  expect(agents[69]).toMatchObject({
    pane_id: "hc:t69",
    agent_session: { source: "kite:codex", value: "test69" },
  });
  expect((await req("agent.read", { target: "hc:t69" })).result).toMatchObject({
    read: { text: "visible" },
  });
  await req("agent.send_keys", { target: "hc:t69", keys: ["ctrl+c"] });
  await expect(req("agent.prompt", { target: "hc:t69", text: "--one\n第二行" })).rejects.toThrow(
    "identity",
  );
  await expect(req("agent.prompt", { target: "hc:t69", text: "no\0" })).rejects.toThrow("invalid");
  await expect(req("agent.send_keys", { target: "hc:t69", keys: ["--bad"] })).rejects.toThrow(
    "invalid",
  );
  const calls = readFileSync(log, "utf8")
    .trim()
    .split("\n")
    .map((s) => JSON.parse(s));
  expect(calls.map((c) => c.method)).toEqual([
    "terminal.list",
    "terminal.read",
    "terminal.keys",
    "terminal.send",
  ]);
  expect(calls[3].params).toEqual({ terminal: "t69", text: "--one\n第二行", wait: false });
});

test("concurrent opens of a retired pane reuse its native thread after the owner exits", async () => {
  const env = {
    HOME: process.env.HOME,
    CODEX_HOME: process.env.CODEX_HOME,
    PATH: process.env.PATH,
  };
  const home = mkdtempSync(join(root, "retired-"));
  process.env.HOME = home;
  process.env.CODEX_HOME = join(home, ".codex");
  process.env.PATH = home;
  try {
    const { binary, logFile } = makeHcFixture();
    writeFileSync(join(home, "codex"), "#!/bin/sh\nexit 1\n", { mode: 0o700 });
    const pane = "w1:p1";
    const id = "f".repeat(32);
    const thread = "11111111-2222-3333-4444-555555555555";
    const reference = { source: "herdr:codex", agent: "codex", kind: "id", value: thread };
    const registry = join(stateDir(), `${registryKey(pane)}.json`);
    const child = Bun.spawn([process.execPath, "-e", "await Bun.stdin.text()"], { stdin: "pipe" });
    const ticks = startTicks(child.pid);
    child.stdin.end();
    await child.exited;
    expect(ticks).toBeDefined();
    writeFileSync(
      registry,
      JSON.stringify({
        protocol: 1,
        pane,
        pid: child.pid,
        start_ticks: ticks,
        socket: join(home, "gone.sock"),
      }),
    );
    const record = {
      id,
      title: "Original",
      provider: "codex",
      reference,
      archived: true,
      pane_id: pane,
      runtime: { backend: "herdr_tui", handle: pane },
    };
    writeFileSync(
      join(catalogRoot(), "sessions.json"),
      JSON.stringify({ version: 1, revision: 4, sessions: [record] }),
    );
    expect((await catalogRead()).sessions[0]?.pane_id).toBe(pane);
    const replies = await Promise.all([sessionOpen(id, binary), sessionOpen(id, binary)]);
    for (const reply of replies)
      expect(reply).toMatchObject({
        agent: { pane_id: "hc:t1", agent_session: { value: thread } },
      });
    expect(existsSync(registry)).toBe(false);
    expect((await catalogRead()).sessions).toMatchObject([
      {
        id,
        title: "Original",
        archived: false,
        reference: { ...reference, source: "kite:codex" },
        runtime: { backend: "herdr_core", handle: "t1" },
      },
    ]);
    expect(readFileSync(logFile, "utf8")).not.toContain('"run"');
  } finally {
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("detached archives retain their thread and reattach by native identity on Core", async () => {
  const env = {
    HOME: process.env.HOME,
    CODEX_HOME: process.env.CODEX_HOME,
    PATH: process.env.PATH,
  };
  const home = mkdtempSync(join(root, "saved-"));
  process.env.HOME = home;
  process.env.CODEX_HOME = join(home, ".codex");
  process.env.PATH = `${home}:${env.PATH}`;
  try {
    const { binary, logFile } = makeHcFixture();
    writeFileSync(join(home, "codex"), "#!/bin/sh\nexit 1\n", { mode: 0o700 });
    const ref = {
      agent: "codex",
      source: "herdr:codex",
      kind: "id",
      value: "11111111-2222-3333-4444-555555555555",
    };
    const canonical = { ...ref, source: "kite:codex" };
    const record = {
      id: "a".repeat(32),
      provider: "codex",
      title: "Archive",
      archived: true,
      pane_id: "retired:slot",
      terminal_id: "retired-terminal",
      workspace_id: "retired",
      reference: ref,
      runtime: { backend: "retired", handle: "slot" },
    };
    const missing = {
      ...record,
      id: "b".repeat(32),
      reference: { ...ref, value: crypto.randomUUID() },
      runtime: undefined,
    };
    const owned = { ...missing, id: "c".repeat(32), pane_id: "unavailable:busy" };
    writeFileSync(join(stateDir(), `${registryKey(owned.pane_id)}.json`), "{}");
    const file = join(catalogRoot(), "sessions.json");
    writeFileSync(
      file,
      JSON.stringify({ version: 1, revision: 2, sessions: [record, missing, owned] }),
    );
    const saved = await catalogRead();
    for (const row of saved.sessions.slice(0, 2)) {
      expect(row).toMatchObject({ pane_id: "", terminal_id: "", workspace_id: "", archived: true });
      expect(row.runtime).toBeUndefined();
    }
    expect(saved.sessions[0]?.reference).toEqual(canonical);
    expect(JSON.parse(readFileSync(file, "utf8")).sessions[0]).toEqual(record);
    await catalogWrite(saved);
    expect(JSON.parse(readFileSync(file, "utf8")).sessions[0]).toMatchObject({
      id: record.id,
      archived: true,
      reference: canonical,
    });
    await expect(sessionOpen(owned.id, binary)).rejects.toThrow(
      "release the original backend owner",
    );
    for (const backend of [binary, "none"]) {
      await expect(sessionOpen(missing.id, backend)).rejects.toThrow("saved thread unavailable");
    }
    await sessionOpen(record.id, binary);
    const current = await catalogRead();
    expect(current.sessions[0]).toMatchObject({
      id: record.id,
      archived: false,
      reference: canonical,
      pane_id: "hc:t1",
      runtime: { backend: "herdr_core", handle: "t1" },
    });
    expect(current.sessions[1]).toMatchObject({
      id: missing.id,
      archived: true,
      reference: { ...missing.reference, source: "kite:codex" },
    });
    expect(readFileSync(logFile, "utf8")).not.toContain('"run"');
    await expect(
      catalogWrite({
        ...current,
        sessions: [...current.sessions, { ...record, id: "d".repeat(32) }],
      }),
    ).rejects.toThrow("unsupported session attachment");
  } finally {
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("catalog writes reject retired attachments and keep the existing Core binding", async () => {
  const before = process.env.HOME;
  process.env.HOME = mkdtempSync(join(root, "cutover-"));
  try {
    const id = "b".repeat(32);
    const ref = { agent: "codex", source: "kite:codex", kind: "id", value: crypto.randomUUID() };
    const record = {
      id,
      provider: "codex",
      title: "Migrated",
      reference: ref,
      terminal_id: "hc:t1",
      pane_id: "hc:t1",
      workspace_id: "hc",
      agent_name: "migrated",
      runtime: { backend: "herdr_core", handle: "t1", owner_id: ref.value },
    };
    await catalogWrite({ revision: 0, sessions: [record] });
    const stale = {
      ...record,
      pane_id: "w1:p1",
      terminal_id: "term_1",
      workspace_id: "w1",
      agent_name: "stale",
      title: "Renamed",
      runtime: { backend: "retired", handle: "w1:p1" },
    };
    const { revision } = await catalogRead();
    await expect(catalogWrite({ revision, sessions: [stale] })).rejects.toThrow(
      "unsupported session attachment",
    );
    expect((await catalogRead()).sessions).toMatchObject([record]);
  } finally {
    if (before === undefined) delete process.env.HOME;
    else process.env.HOME = before;
  }
});

test("isIdleShellProcessInfo distinguishes idle shells from direct-launched Codex terminals", () => {
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: true,
      foreground_processes: [{ pid: 4200, name: "sh", argv: ["/bin/sh"] }],
    }),
  ).toBe(true);
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: true,
      foreground_processes: [{ pid: 4200, name: "bash", argv: ["/bin/bash"] }],
    }),
  ).toBe(true);
  // Direct-launched `codex --remote` has shell_pid === fg_pid, but is NOT an idle shell.
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: true,
      foreground_processes: [
        { pid: 4200, name: "codex", argv: ["/usr/bin/codex", "--remote", "unix:///tmp/a.sock"] },
      ],
    }),
  ).toBe(false);
  // Unknown foreground or mismatched pgid must never be treated as an idle shell.
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: false,
      foreground_processes: [{ pid: 4200, name: "sh", argv: ["/bin/sh"] }],
    }),
  ).toBe(false);
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4201,
      foreground_known: true,
      foreground_processes: [{ pid: 4201, name: "sh", argv: ["/bin/sh"] }],
    }),
  ).toBe(false);
  // Mock fixtures that omit foreground_processes still count as idle when pgid === shell_pid.
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: true,
      foreground_processes: [],
    }),
  ).toBe(true);
  // Argv0-only entries fall back cleanly to shell name detection.
  expect(
    isIdleShellProcessInfo({
      shell_pid: 4200,
      foreground_process_group_id: 4200,
      foreground_known: true,
      foreground_processes: [{ pid: 4200, argv: ["/usr/bin/codex"] }],
    }),
  ).toBe(false);
});

test("isCodexForegroundProcess verifies executable/wrapper entrypoint and never trusts --remote socket URI", () => {
  const sock = "unix:///tmp/codex-abcdef0123456789abcd.sock";
  // Positive: direct, full-path, native vendor binary, and runtime-wrapped Codex entrypoints.
  for (const proc of [
    { pid: 10, name: "codex", argv: ["codex", "--remote", sock, "resume", "t1"] },
    {
      pid: 10,
      name: "/opt/homebrew/bin/codex",
      argv: ["/opt/homebrew/bin/codex", "--remote", sock],
    },
    {
      pid: 10,
      name: "codex-x86_64-un",
      argv: ["/opt/codex/codex-x86_64-unknown-linux-musl", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "/usr/local/lib/node_modules/@openai/codex/bin/codex.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--no-warnings", "/opt/codex/bin/codex.mjs", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "-r", "/tmp/preload.js", "/opt/codex/bin/codex.cjs", "--remote", sock],
    },
    {
      pid: 10,
      name: "env",
      argv: [
        "/usr/bin/env",
        "NODE_ENV=production",
        "node",
        "/opt/codex/codex.js",
        "--remote",
        sock,
      ],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--inspect", "/opt/codex/codex.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--max-old-space-size=4096", "/opt/codex/codex.js", "--remote", sock],
    },
    { pid: 10, name: "bun", argv: ["bun", "run", "/opt/codex/codex.js", "--remote", sock] },
    {
      pid: 10,
      name: "bun",
      argv: ["bun", "--preload", "/tmp/p.js", "/opt/codex/codex.js", "--remote", sock],
    },
  ]) {
    expect(isCodexForegroundProcess(proc, 10)).toBe(true);
  }

  // Negative (B-7): non-Codex scripts and ANY unrecognized runtime/env options fail closed.
  for (const proc of [
    { pid: 10, name: "node", argv: ["node", "inspect.js", "--remote", sock] },
    { pid: 10, name: "node", argv: ["node", "-e", "console.log('codex')", "--remote", sock] },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--eval=console.log(1)", "codex.js", "--remote", sock],
    },
    { pid: 10, name: "node", argv: ["node", "--print=1", "codex.js", "--remote", sock] },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--diagnostic-dir", "codex", "inspect.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--unknown-flag", "codex", "inspect.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--max-old-space-size", "codex", "inspect.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "bun",
      argv: ["bun", "--unknown-flag", "codex", "inspect.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "env",
      argv: ["env", "-S", "node inspect.js", "codex", "--remote", sock],
    },
    {
      pid: 10,
      name: "env",
      argv: ["env", "--unknown", "codex", "inspect.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "--inspect", "inspect.js", "codex.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "inspect.js", "/opt/codex/codex.js", "--remote", sock],
    },
    {
      pid: 10,
      name: "node",
      argv: ["node", "-r", "/opt/codex/codex.js", "inspect.js", "--remote", sock],
    },
    { pid: 10, name: "node", argv: ["node", "--remote", sock] },
    { pid: 10, name: "node", argv: ["node", "/tmp/codex-abc.sock", "--remote", sock] },
    { pid: 10, name: "python3", argv: ["python3", "codex.py", "--remote", sock] },
    { pid: 10, name: "sh", argv: ["/bin/sh", "-c", `codex --remote ${sock}`] },
    { pid: 99, name: "codex", argv: ["codex", "--remote", sock] },
  ]) {
    expect(isCodexForegroundProcess(proc, 10)).toBe(false);
  }
});

test("resolveTerminalForeground refreshes stale shell foreground via localForeground", () => {
  let probeCalls = 0;
  const staleShell = {
    address: "t1",
    foreground: { pid: 100, pgid: 100, name: "sh" },
  };
  expect(
    resolveTerminalForeground(staleShell, () => {
      probeCalls += 1;
      return { pid: 101, pgid: 101, name: "codex", argv: ["codex", "--remote"] };
    }),
  ).toEqual({ pid: 101, pgid: 101, name: "codex", argv: ["codex", "--remote"] });
  expect(probeCalls).toBe(1);

  // Falls back to reported shell foreground when localForeground returns undefined.
  expect(resolveTerminalForeground(staleShell, () => undefined)).toEqual({
    pid: 100,
    pgid: 100,
    name: "sh",
  });

  // Missing foreground triggers local probe.
  expect(
    resolveTerminalForeground({ address: "t2" }, () => ({ pid: 200, pgid: 200, name: "sh" })),
  ).toEqual({ pid: 200, pgid: 200, name: "sh" });

  // Non-shell reported foreground does NOT invoke localForeground.
  let skipped = 0;
  expect(
    resolveTerminalForeground({ address: "t3", foreground: { pid: 300, name: "codex" } }, () => {
      skipped += 1;
      return { pid: 301, name: "sh" };
    }),
  ).toEqual({ pid: 300, name: "codex" });
  expect(skipped).toBe(0);
});

test("launchCoreCodexTerminal launches codex --remote directly and retries on name_taken", async () => {
  const prevPath = process.env.PATH;
  const dir = mkdtempSync(join(root, "direct-hc-"));
  const fakeCodex = join(dir, "codex");
  const fakeHc = join(dir, "herdr-core");
  const logFile = join(dir, "hc-runs.jsonl");
  writeFileSync(fakeCodex, "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  writeFileSync(
    fakeHc,
    `#!${process.execPath}
import { appendFileSync } from "node:fs";
const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
if (args.includes("--name")) {
  console.error(JSON.stringify({ error: { kind: "name_taken", message: "name already in use" } }));
  process.exit(1);
}
console.log(JSON.stringify({ address: "t9", workspace_id: "hc", pid: 43210 }));
`,
    { mode: 0o700 },
  );
  process.env.PATH = `${dir}:${prevPath ?? ""}`;
  try {
    const recordId = "a".repeat(32);
    const thread = "11111111-2222-3333-4444-555555555555";
    const socket = "/tmp/codex-test.sock";
    const launched = await launchCoreCodexTerminal(fakeHc, {
      cwd: "/ws/demo",
      label: "kite-codex-aaaaaaaa",
      kiteRecord: recordId,
      thread,
      socket,
    });
    expect(launched).toEqual({
      pane: "hc:t9",
      rawId: "t9",
      workspaceId: "hc",
      pid: 43210,
    });
    const calls = readFileSync(logFile, "utf8")
      .trim()
      .split("\n")
      .map((line) => JSON.parse(line) as string[]);
    expect(calls).toHaveLength(2);
    expect(calls[0]).toEqual([
      "run",
      "--bg",
      "--no-parent",
      "--json",
      "--cwd",
      "/ws/demo",
      "--label",
      `kite_record=${recordId}`,
      "--label",
      "kite_agent=codex",
      "--label",
      `kite_session_id=${thread}`,
      "--rm",
      "--name",
      "kite-codex-aaaaaaaa",
      "--",
      fakeCodex,
      "--remote",
      `unix://${socket}`,
      "-c",
      "check_for_update_on_startup=false",
      "resume",
      thread,
    ]);
    expect(calls[1]).not.toContain("--name");
    expect(calls[1]).toContain(fakeCodex);

    await expect(
      launchCoreCodexTerminal(fakeHc, {
        kiteRecord: "bad-id",
        thread,
        socket,
      }),
    ).rejects.toThrow("invalid Kite terminal owner");
    await expect(
      launchCoreCodexTerminal(fakeHc, {
        kiteRecord: recordId,
        thread: "not-a-uuid",
        socket,
      }),
    ).rejects.toThrow("invalid Codex thread ID");
    await expect(
      launchCoreCodexTerminal(fakeHc, {
        kiteRecord: recordId,
        thread,
        socket: "/tmp/bad\nsock",
      }),
    ).rejects.toThrow("invalid Codex backend socket");
  } finally {
    if (prevPath === undefined) delete process.env.PATH;
    else process.env.PATH = prevPath;
  }
});
