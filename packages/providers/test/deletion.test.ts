import { afterEach, beforeEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { SessionRecord } from "@kite/protocol";
import { live, startTicks, tryLock } from "@kite/runtime";
import { catalogRead, catalogRoot, catalogWrite, patchSession } from "../src/catalog";
import { registryPath } from "../src/codex";
import { type SessionTerminator, sessionDelete, sessionTerminators } from "../src/deletion";

let root = "",
  previousHome: string | undefined;
beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "kite-delete-test-"));
  previousHome = process.env.HOME;
  process.env.HOME = root;
});
afterEach(() => {
  if (previousHome === undefined) delete process.env.HOME;
  else process.env.HOME = previousHome;
  rmSync(root, { recursive: true, force: true });
});
function record(archived = false): SessionRecord {
  return {
    id: "a".repeat(32),
    provider: "codex",
    title: "Disposable session",
    archived,
    pane_id: "hc:owned",
    terminal_id: "owned-terminal",
    workspace_id: "",
    agent_name: "",
    reference: { source: "kite:codex", agent: "codex", kind: "id", value: crypto.randomUUID() },
  };
}
function adapter(terminate: (record: SessionRecord) => Promise<void>): SessionTerminator {
  return {
    ownerLock: () => join(root, "owner.lock"),
    sharesOwner: () => false,
    terminate: async (record) => {
      await terminate(record);
      return undefined;
    },
  };
}
for (const archived of [false, true])
  test(`deletes ${archived ? "archived" : "active"} work only after its owner and tools stop`, async () => {
    const r = record(archived),
      other = { ...record(), id: "b".repeat(32), pane_id: "hc:other" };
    await catalogWrite({ revision: 0, sessions: [r, other] });
    const history = join(root, "provider-history.jsonl");
    writeFileSync(history, "provider-owned history");
    const child = Bun.spawn([process.execPath, "-e", "setInterval(()=>{},1000)"], {
      stdout: "ignore",
      stderr: "ignore",
    });
    try {
      const result = await sessionDelete(r.id, "unused", {
        codex: adapter(async () => {
          expect(existsSync(join(catalogRoot(), "deleted-sessions"))).toBe(false);
          expect(
            JSON.parse(await Bun.file(join(catalogRoot(), "sessions.json")).text()).sessions,
          ).toHaveLength(2);
          child.kill();
          await child.exited;
        }),
      });
      expect(child.signalCode).toBe("SIGTERM");
      expect(result.sessions).toEqual([other]);
      expect(result.revision).toBe(2);
      expect((await sessionDelete(r.id, "unused")).sessions).toEqual([other]);
      expect((await catalogRead()).sessions).toEqual([other]);
      expect(await Bun.file(history).text()).toBe("provider-owned history");
    } finally {
      child.kill();
      await child.exited;
    }
  });
test("failed release keeps the record visible and permits a later retry", async () => {
  const r = record();
  await catalogWrite({ revision: 0, sessions: [r] });
  await expect(
    sessionDelete(r.id, "unused", {
      codex: adapter(async () => {
        throw new Error("scope still populated");
      }),
    }),
  ).rejects.toThrow("scope still populated");
  expect((await catalogRead()).sessions).toEqual([r]);
  expect(existsSync(join(catalogRoot(), "deleted-sessions"))).toBe(false);
  expect(
    (await sessionDelete(r.id, "unused", { codex: adapter(async () => {}) })).sessions,
  ).toEqual([]);
});
test("drafts and already stopped sessions delete without a running provider", async () => {
  const r = { ...record(), reference: null, pane_id: "", terminal_id: "" };
  await catalogWrite({ revision: 0, sessions: [r] });
  expect((await sessionDelete(r.id, "unavailable", {})).sessions).toEqual([]);
  await expect(sessionDelete("../unsafe", "unused", {})).rejects.toThrow("invalid session ID");
});
test("shared references, panes and alias owners never terminate another session", async () => {
  for (const kind of ["reference", "pane", "owner"]) {
    const r = { ...record(), id: crypto.randomUUID().replaceAll("-", "") };
    const other = {
      ...record(),
      id: crypto.randomUUID().replaceAll("-", ""),
      pane_id: "hc:other",
      ...(kind === "reference" ? { reference: r.reference } : {}),
      ...(kind === "pane" ? { pane_id: r.pane_id } : {}),
    };
    const catalog = await catalogRead();
    await catalogWrite({ ...catalog, sessions: [r, other] });
    const a = adapter(async () => {
      throw new Error("another session was stopped");
    });
    a.sharesOwner = () => kind === "owner";
    await expect(sessionDelete(r.id, "unused", { codex: a })).rejects.toThrow(
      "session owner is shared",
    );
    expect((await catalogRead()).sessions).toHaveLength(2);
  }
});
test("the owner lease fences resume and the catalog lease fences stale writes", async () => {
  const r = record();
  await catalogWrite({ revision: 0, sessions: [r] });
  let started!: () => void, finish!: () => void;
  const entered = new Promise<void>((resolve) => {
    started = resolve;
  });
  const gate = new Promise<void>((resolve) => {
    finish = resolve;
  });
  const deleting = sessionDelete(r.id, "unused", {
    codex: adapter(async () => {
      started();
      await gate;
    }),
  });
  await entered;
  expect(tryLock(join(root, "owner.lock"))).toBeUndefined();
  expect(tryLock(join(catalogRoot(), "sessions.lock"))).toBeUndefined();
  const staleWrite = catalogWrite({ revision: 1, sessions: [r] });
  finish();
  await deleting;
  expect(await staleWrite).toEqual({ conflict: true });
  const fresh = await catalogRead();
  const rediscovery = { ...r, id: "c".repeat(64) };
  expect(await catalogWrite({ ...fresh, sessions: [r, rediscovery] })).toMatchObject({
    sessions: [],
  });
  expect((await catalogRead()).sessions).toEqual([]);
});
test("session identity is rechecked after waiting for its owner lease", async () => {
  const r = record();
  await catalogWrite({ revision: 0, sessions: [r] });
  const a = adapter(async () => {
    throw new Error("changed session stopped");
  });
  a.ownerLock = () => {
    void patchSession(r.id, {
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: crypto.randomUUID() },
    });
    return join(root, "owner.lock");
  };
  await expect(sessionDelete(r.id, "unused", { codex: a })).rejects.toThrow(
    "session changed during deletion",
  );
  expect((await catalogRead()).sessions).toHaveLength(1);
});

test("sessionDelete terminates a direct-launched Codex terminal where shell_pid equals fg_pid", async () => {
  if (process.platform !== "linux") return;
  const thread = "77777777-8888-4999-8aaa-bbbbbbbbbbbb";
  const pane = "hc:t5";
  const socket = join(root, "direct-del.sock");
  // Spawn a session-leader child whose argv contains `--remote unix://<socket>` (matching direct `hc run -- codex --remote`).
  const tui = Bun.spawn(
    [
      "setsid",
      process.execPath,
      "-e",
      "setInterval(() => {}, 1000)",
      "--remote",
      `unix://${socket}`,
      "resume",
      thread,
    ],
    { stdout: "ignore", stderr: "ignore" },
  );
  const ownerProc = Bun.spawn(
    [
      "setsid",
      process.execPath,
      "-e",
      "setInterval(() => {}, 1000)",
      "app-server",
      `unix://${socket}`,
    ],
    {
      stdout: "ignore",
      stderr: "ignore",
    },
  );
  const server = Bun.serve({
    unix: socket,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (!msg.id) return;
        if (msg.method === "thread/loaded/list") {
          ws.send(JSON.stringify({ id: msg.id, result: { data: [thread] } }));
        } else {
          ws.send(JSON.stringify({ id: msg.id, result: {} }));
        }
      },
    },
  });
  chmodSync(socket, 0o600);
  const fakeHc = join(root, "herdr-core");
  writeFileSync(
    fakeHc,
    `#!${process.execPath}
const args = process.argv.slice(2);
if (args[0] === "--version") { console.log("hc 0.1.23"); process.exit(0); }
if (args[0] === "ls") {
  console.log(JSON.stringify({
    hidden_finished: 0,
    terminals: [{
      address: "t5",
      name: "direct-codex",
      state: "live",
      turn: 1,
      labels: { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
      foreground: { pid: ${tui.pid}, pgid: ${tui.pid}, name: "codex" }
    }]
  }));
  process.exit(0);
}
if (args[0] === "get") {
  console.log(JSON.stringify({
    address: "t5",
    name: "direct-codex",
    state: "live",
    pid: ${tui.pid},
    labels: { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
    foreground: {
      pid: ${tui.pid},
      pgid: ${tui.pid},
      name: "codex",
      argv: ["codex", "--remote", ${JSON.stringify(`unix://${socket}`)}, "resume", ${JSON.stringify(thread)}]
    }
  }));
  process.exit(0);
}
if (args[0] === "connect") {
  const req = JSON.parse(await Bun.stdin.text());
  if (req.method === "terminal.list") {
    console.log(JSON.stringify({
      id: req.id,
      jsonrpc: "2.0",
      result: {
        terminals: [{
          address: "t5",
          name: "direct-codex",
          state: "live",
          turn: 1,
          labels: { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
          foreground: { pid: ${tui.pid}, pgid: ${tui.pid}, name: "codex" }
        }]
      }
    }));
    process.exit(0);
  }
  if (req.method === "terminal.get") {
    console.log(JSON.stringify({
      id: req.id,
      jsonrpc: "2.0",
      result: {
        address: "t5",
        name: "direct-codex",
        state: "live",
        pid: ${tui.pid},
        labels: { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
        foreground: {
          pid: ${tui.pid},
          pgid: ${tui.pid},
          name: "codex",
          argv: ["codex", "--remote", ${JSON.stringify(`unix://${socket}`)}, "resume", ${JSON.stringify(thread)}]
        }
      }
    }));
    process.exit(0);
  }
}
process.exit(0);
`,
    { mode: 0o700 },
  );
  try {
    // Wait until setsid has exec'd bun so /proc/<pid>/cmdline has --remote.
    let tuiTicks = "";
    for (let i = 0; i < 40; i++) {
      tuiTicks = startTicks(tui.pid) ?? "";
      const cmdline = await Bun.file(`/proc/${tui.pid}/cmdline`)
        .text()
        .catch(() => "");
      if (tuiTicks && cmdline.includes("--remote")) break;
      await Bun.sleep(20);
    }
    let ownerTicks = "";
    for (let i = 0; i < 40; i++) {
      ownerTicks = startTicks(ownerProc.pid) ?? "";
      const cmdline = await Bun.file(`/proc/${ownerProc.pid}/cmdline`)
        .text()
        .catch(() => "");
      if (ownerTicks && cmdline.includes("app-server")) break;
      await Bun.sleep(20);
    }
    expect(ownerTicks).toBeTruthy();
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ownerTicks,
        socket,
        last_open_ms: Date.now(),
      }),
    );
    const r: SessionRecord = {
      id: "f".repeat(32),
      provider: "codex",
      title: "Direct Core Codex Delete",
      archived: false,
      pane_id: pane,
      terminal_id: pane,
      workspace_id: "hc",
      agent_name: "direct-codex",
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
    };
    await catalogWrite({ revision: 0, sessions: [r] });
    const result = await sessionDelete(r.id, fakeHc, sessionTerminators(fakeHc));
    expect(result.sessions).toEqual([]);
    // Both the direct-launched `codex` terminal (shell_pid === fg_pid) AND the owner MUST be stopped.
    expect(live(tui.pid, tuiTicks)).toBe(false);
    expect(live(ownerProc.pid, ownerTicks)).toBe(false);
  } finally {
    server.stop(true);
    if (tui.exitCode === null) {
      tui.kill("SIGKILL");
      await tui.exited;
    }
    if (ownerProc.exitCode === null) {
      ownerProc.kill("SIGKILL");
      await ownerProc.exited;
    }
  }
});

test("sessionDelete terminates wrapped and path-named direct Codex terminals but skips bare shells", async () => {
  if (process.platform !== "linux") return;
  const cases = [
    {
      label: "wrapped-node-codex",
      fgName: "node",
      fgArgv: (socket: string, thread: string) => [
        "node",
        "/usr/local/lib/node_modules/@openai/codex/bin/codex.js",
        "--remote",
        `unix://${socket}`,
        "resume",
        thread,
      ],
      expectTuiStopped: true,
    },
    {
      label: "path-named-codex",
      fgName: "/opt/homebrew/bin/codex",
      fgArgv: (socket: string, thread: string) => [
        "/opt/homebrew/bin/codex",
        "--remote",
        `unix://${socket}`,
        "resume",
        thread,
      ],
      expectTuiStopped: true,
    },
    {
      label: "bare-shell-not-killed",
      fgName: "sh",
      fgArgv: (socket: string, thread: string) => [
        "/bin/sh",
        "-c",
        `codex --remote unix://${socket} resume ${thread}`,
      ],
      expectTuiStopped: false,
    },
    {
      label: "non-codex-node-script-not-killed",
      fgName: "node",
      fgArgv: (socket: string, thread: string) => [
        "node",
        "inspect.js",
        "--remote",
        `unix://${socket}`,
        "resume",
        thread,
      ],
      expectTuiStopped: false,
    },
    {
      label: "unknown-node-flag-value-codex-not-killed",
      fgName: "node",
      fgArgv: (socket: string, thread: string) => [
        "node",
        "--diagnostic-dir",
        "codex",
        "inspect.js",
        "--remote",
        `unix://${socket}`,
        "resume",
        thread,
      ],
      expectTuiStopped: false,
    },
  ] as const;

  for (const [idx, c] of cases.entries()) {
    const thread = crypto.randomUUID();
    const pane = `hc:w${idx}`;
    const socket = join(root, `codex-wrap-del-${idx}.sock`);
    const tui = Bun.spawn(
      [
        "setsid",
        process.execPath,
        "-e",
        "setInterval(() => {}, 1000)",
        "--remote",
        `unix://${socket}`,
        "resume",
        thread,
      ],
      { stdout: "ignore", stderr: "ignore" },
    );
    const ownerProc = Bun.spawn(
      [
        "setsid",
        process.execPath,
        "-e",
        "setInterval(() => {}, 1000)",
        "app-server",
        `unix://${socket}`,
      ],
      { stdout: "ignore", stderr: "ignore" },
    );
    const server = Bun.serve({
      unix: socket,
      fetch(req, srv) {
        if (srv.upgrade(req)) return;
        return new Response("upgrade required", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
          if (!msg.id) return;
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: msg.method === "thread/loaded/list" ? { data: [thread] } : {},
            }),
          );
        },
      },
    });
    chmodSync(socket, 0o600);
    const hcDir = join(root, `wrap-hc-${idx}`);
    mkdirSync(hcDir, { recursive: true });
    const fakeHc = join(hcDir, "herdr-core");
    const fgArgv = c.fgArgv(socket, thread);
    writeFileSync(
      fakeHc,
      `#!${process.execPath}
const args = process.argv.slice(2);
if (args[0] === "--version") { console.log("hc 0.1.23"); process.exit(0); }
const terminal = {
  address: ${JSON.stringify(`w${idx}`)},
  name: ${JSON.stringify(c.label)},
  state: "live",
  turn: 1,
  pid: ${tui.pid},
  labels: { kite_agent: "codex", kite_session_id: ${JSON.stringify(thread)} },
  foreground: { pid: ${tui.pid}, pgid: ${tui.pid}, name: ${JSON.stringify(c.fgName)}, argv: ${JSON.stringify(fgArgv)} }
};
if (args[0] === "get") {
  console.log(JSON.stringify(terminal));
  process.exit(0);
}
if (args[0] === "connect") {
  const req = JSON.parse(await Bun.stdin.text());
  if (req.method === "terminal.list") {
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: { terminals: [terminal] } }));
    process.exit(0);
  }
  if (req.method === "terminal.get") {
    console.log(JSON.stringify({ id: req.id, jsonrpc: "2.0", result: terminal }));
    process.exit(0);
  }
}
process.exit(0);
`,
      { mode: 0o700 },
    );
    try {
      let tuiTicks = "";
      for (let i = 0; i < 40; i++) {
        tuiTicks = startTicks(tui.pid) ?? "";
        const cmdline = await Bun.file(`/proc/${tui.pid}/cmdline`)
          .text()
          .catch(() => "");
        if (tuiTicks && cmdline.includes("--remote")) break;
        await Bun.sleep(20);
      }
      let ownerTicks = "";
      for (let i = 0; i < 40; i++) {
        ownerTicks = startTicks(ownerProc.pid) ?? "";
        const cmdline = await Bun.file(`/proc/${ownerProc.pid}/cmdline`)
          .text()
          .catch(() => "");
        if (ownerTicks && cmdline.includes("app-server")) break;
        await Bun.sleep(20);
      }
      expect(tuiTicks).toBeTruthy();
      expect(ownerTicks).toBeTruthy();
      writeFileSync(
        registryPath(pane),
        JSON.stringify({
          protocol: 1,
          pane,
          pid: ownerProc.pid,
          start_ticks: ownerTicks,
          socket,
          last_open_ms: Date.now(),
        }),
      );
      const id = crypto.randomUUID().replaceAll("-", "");
      const rec: SessionRecord = {
        id,
        provider: "codex",
        title: c.label,
        archived: false,
        pane_id: pane,
        terminal_id: pane,
        workspace_id: "hc",
        agent_name: c.label,
        reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
      };
      const catalog = await catalogRead();
      await catalogWrite({ ...catalog, sessions: [...catalog.sessions, rec] });
      await sessionDelete(id, fakeHc, sessionTerminators(fakeHc));
      expect(live(ownerProc.pid, ownerTicks)).toBe(false);
      expect(live(tui.pid, tuiTicks)).toBe(!c.expectTuiStopped);
    } finally {
      server.stop(true);
      if (tui.exitCode === null) {
        tui.kill("SIGKILL");
        await tui.exited;
      }
      if (ownerProc.exitCode === null) {
        ownerProc.kill("SIGKILL");
        await ownerProc.exited;
      }
    }
  }
});
