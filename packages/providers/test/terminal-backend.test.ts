import { afterAll, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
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
  isValidOwnerHandle,
  normalizeRuntimeAttachment,
  probeHerdrCoreVersion,
  rawTerminalRequest,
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
      source: "hc:codex",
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

test("catalog preserves runtime attachment across legacy CAS writes and fences cross-source deletion", async () => {
  const prevHome = process.env.HOME;
  const fakeHome = mkdtempSync(join(root, "catalog-home-"));
  process.env.HOME = fakeHome;
  try {
    const thread = "22222222-3333-4444-5555-666666666666";
    const id = "b".repeat(32);
    const first = await catalogWrite({
      revision: 0,
      sessions: [
        {
          id,
          provider: "codex",
          title: "Decoupled session",
          cwd: "/ws/demo",
          archived: false,
          reference: { source: "herdr:codex", agent: "codex", kind: "id", value: thread },
          runtime: { backend: "herdr_core", handle: "t1", workspace_id: "hc", owner_id: thread },
        },
      ],
    });
    expect("conflict" in first).toBe(false);

    // Legacy client omitting `runtime` must preserve previous `runtime`
    const second = await catalogWrite({
      revision: 1,
      sessions: [
        {
          id,
          provider: "codex",
          title: "Renamed by legacy client",
          cwd: "/ws/demo",
          archived: false,
          reference: { source: "herdr:codex", agent: "codex", kind: "id", value: thread },
        },
      ],
    });
    expect("conflict" in second).toBe(false);
    const loaded = await catalogRead();
    expect(loaded.sessions[0]?.runtime).toEqual({
      backend: "herdr_core",
      handle: "t1",
      workspace_id: "hc",
      owner_id: thread,
    });

    // Deleting a herdr:codex session also fences hc:codex and kite:codex rediscovery
    markSessionDeleted({
      id,
      provider: "codex",
      title: "Decoupled session",
      cwd: "/ws/demo",
      archived: false,
      reference: { source: "herdr:codex", agent: "codex", kind: "id", value: thread },
    });
    expect(
      sessionDeleted({
        id: "c".repeat(32),
        provider: "codex",
        title: "Rediscovered under hc",
        cwd: "/ws/demo",
        archived: false,
        reference: { source: "hc:codex", agent: "codex", kind: "id", value: thread },
      }),
    ).toBe(true);
    expect(
      sessionDeleted({
        id: "d".repeat(32),
        provider: "codex",
        title: "Rediscovered direct",
        cwd: "/ws/demo",
        archived: false,
        reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
      }),
    ).toBe(true);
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
    agent_session: { source: "hc:codex", value: "test69" },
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
    expect(saved.sessions[0]?.reference).toEqual(ref);
    expect(JSON.parse(readFileSync(file, "utf8")).sessions[0]).toEqual(record);
    await catalogWrite(saved);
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
      reference: ref,
      pane_id: "hc:t1",
      runtime: { backend: "herdr_core", handle: "t1" },
    });
    expect(current.sessions[1]).toMatchObject({
      id: missing.id,
      archived: true,
      reference: missing.reference,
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

test("a connected client with a stale pane may rename but cannot undo a Core migration", async () => {
  const before = process.env.HOME;
  process.env.HOME = mkdtempSync(join(root, "cutover-"));
  try {
    const id = "b".repeat(32);
    const ref = { agent: "codex", source: "herdr:codex", kind: "id", value: crypto.randomUUID() };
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
    await catalogWrite({ revision, sessions: [stale] });
    expect((await catalogRead()).sessions).toMatchObject([{ ...record, title: "Renamed" }]);
  } finally {
    if (before === undefined) delete process.env.HOME;
    else process.env.HOME = before;
  }
});
