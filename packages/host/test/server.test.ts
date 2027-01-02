import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import {
  appendFileSync,
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { gunzipSync } from "node:zlib";
import { array, check, type Json, json, object, parse, string } from "@kite/protocol";
import { newHarnessThread } from "@kite/providers/harness";
import {
  bounded,
  lines,
  live,
  privateDir,
  sha256,
  sleep,
  startTicks,
  tryLock,
} from "@kite/runtime";
import { RpcProcess } from "@kite/runtime/rpc";
import { listening } from "@kite/runtime/socket";
import { AcpRpc } from "../src/acp";

const root = mkdtempSync(join(tmpdir(), "kite-ts-test-")),
  cli = resolve("target/bun/host.js"),
  fixture = resolve("packages/host/test/fixtures/native.ts");
beforeAll(async () => {
  const build = Bun.spawn([process.execPath, "run", "scripts/build-host.ts"], {
    stdout: "ignore",
    stderr: "pipe",
  });
  check((await build.exited) === 0, await new Response(build.stderr).text());
});
afterAll(() => {
  if (!process.env.KITE_KEEP_FIXTURES) rmSync(root, { recursive: true, force: true });
  else console.error(root);
});
const env = (home: string, extra: NodeJS.ProcessEnv = {}) => ({
  ...process.env,
  KITE_HOST_BACKEND_PATH: cli,
  HOME: home,
  CODEX_HOME: join(home, ".codex"),
  CODEX_THREAD_ID: undefined,
  KITE_SESSION_ID: undefined,
  KITE_AGENT_RESOURCE_CONTROL: "0",
  KITE_ENABLE_DSH: "0",
  KITE_ENABLE_PLY: "0",
  KITE_ENABLE_ANTIGRAVITY: "0",
  KITE_ENABLE_PI: "0",
  KITE_HARNESS_STATE_DIR: join(home, "harnesses"),
  ...extra,
});
async function command(
  home: string,
  args: string[],
  data?: string | Buffer,
  extra: NodeJS.ProcessEnv = {},
): Promise<{ code: number; stdout: Buffer; stderr: Buffer }> {
  const child = Bun.spawn([process.execPath, cli, ...args], {
    env: env(home, extra),
    stdin: data ? Buffer.from(data) : "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const [code, stdout, stderr] = await Promise.all([
    child.exited,
    bounded(child.stdout, 40 * 1024 * 1024),
    bounded(child.stderr, 65536),
  ]);
  return { code, stdout, stderr };
}
const fresh = () => privateDir(join(root, crypto.randomUUID()));
const row = (id = "a".repeat(32), provider = "ply") => ({
  id,
  provider,
  title: "Owned fixture",
  reference: null,
  cwd: root,
  terminal_id: "",
  pane_id: "",
  workspace_id: "",
  agent_name: "",
});
test("Core resource startup validates the catalog binding and waits for an idle shell before admission", async () => {
  const home = fresh();
  const pane = "hc:t5",
    id = "b".repeat(32);
  const hc = join(home, "herdr-core");
  const dir = privateDir(join(home, ".local/bin"));
  const node = join(dir, "kite-node");
  const stamp = join(home, "admission-request");
  const draft = { ...row(id, "codex"), pane_id: pane, terminal_id: pane };
  expect(
    (await command(home, ["catalog-write"], JSON.stringify({ revision: 0, sessions: [draft] })))
      .code,
  ).toBe(0);
  writeFileSync(
    node,
    '#!/bin/sh\nprintf "%s" "$*" > "$HOME/admission-request"\necho \'{"allowed":false}\'\n',
    { mode: 0o700 },
  );
  const make = (label: string, front: number) => {
    // Only a verified binding can reach the stub. Never touch the host's actual slice.
    const base = { state: "live", pid: 999998, labels: { kite_record: label } };
    const fg = { ...base, foreground: { name: "sh", pid: front } };
    writeFileSync(
      hc,
      [
        "#!/bin/sh",
        'test "$1" = get && test "$2" = t5 || exit 1',
        'if test ! -e "$HOME/seen"; then',
        '  touch "$HOME/seen"',
        `  echo '${JSON.stringify(base)}'`,
        "else",
        `  echo '${JSON.stringify(fg)}'`,
        "fi",
      ].join("\n"),
      { mode: 0o700 },
    );
  };
  const args = [
    "resources",
    "exec-agent",
    "--pane",
    pane,
    "--terminal-path",
    hc,
    "--",
    "/bin/false",
  ];
  make("d".repeat(32), 999998);
  expect((await command(home, args)).stderr.toString()).toContain("not bound");
  expect(existsSync(stamp)).toBe(false);
  make(id, 999999);
  expect((await command(home, args)).stderr.toString()).toContain("not an available shell");
  expect(existsSync(stamp)).toBe(false);
  rmSync(join(home, "seen"));
  make(id, 999998);
  expect((await command(home, args)).stderr.toString()).toContain("resource admission denied");
  expect(readFileSync(stamp, "utf8")).toContain("resource-admit --pane hc:t5 --pid");
});

describe("catalog and owned upload CLI", () => {
  test("the CLI deletes drafts idempotently and fences stale catalog writes", async () => {
    const home = fresh();
    expect(
      (await command(home, ["catalog-write"], JSON.stringify({ revision: 0, sessions: [row()] })))
        .code,
    ).toBe(0);
    const args = ["session-delete", "--id", "a".repeat(32), "--terminal-path", "unavailable"];
    const deleted = await command(home, args);
    expect(deleted.code).toBe(0);
    expect(object(parse(deleted.stdout.toString())).sessions).toEqual([]);
    expect((await command(home, args)).code).toBe(0);
    const stale = await command(
      home,
      ["catalog-write"],
      JSON.stringify({ revision: 1, sessions: [row()] }),
    );
    expect(object(parse(stale.stdout.toString())).conflict).toBe(true);
    const freshWrite = await command(
      home,
      ["catalog-write"],
      JSON.stringify({ revision: 2, sessions: [row()] }),
    );
    expect(object(parse(freshWrite.stdout.toString())).sessions).toEqual([]);
  });
  test("the CLI reads and deletes a legacy draft alongside other unbound sessions", async () => {
    const home = fresh(),
      id = "a".repeat(32),
      peer = row("b".repeat(32), "antigravity");
    const catalogPath = join(privateDir(join(home, ".local/share/kite")), "sessions.json");
    writeFileSync(
      catalogPath,
      JSON.stringify({
        version: 1,
        revision: 1,
        sessions: [
          { id, provider: "antigravity", title: "Legacy draft", reference: null },
          { ...peer, terminal_id: null },
        ],
      }),
    );
    const read = await command(home, ["catalog-read"]);
    expect(read.code).toBe(0);
    expect(object(parse(read.stdout.toString())).sessions).toMatchObject(
      [id, peer.id].map((id) => ({
        id,
        terminal_id: "",
        pane_id: "",
        workspace_id: "",
        agent_name: "",
      })),
    );
    const deleted = await command(home, [
      "session-delete",
      "--id",
      id,
      "--terminal-path",
      "unavailable",
    ]);
    expect(deleted.code, deleted.stderr.toString()).toBe(0);
    expect(object(parse(deleted.stdout.toString())).sessions).toMatchObject(
      [peer].map((r) => ({
        id: r.id,
        reference: null,
        terminal_id: "",
      })),
    );
  });
  test("accepts the Rust Catalog wire DTO without an on-disk version field", async () => {
    const home = fresh();
    const result = await command(
      home,
      ["catalog-write"],
      JSON.stringify({ revision: 0, now_ms: 1, sessions: [row()] }),
    );
    expect(result.code).toBe(0);
    const saved = object(parse(result.stdout.toString()));
    expect(saved.version).toBe(1);
    expect(saved.revision).toBe(1);
    expect(array(saved.sessions)).toHaveLength(1);
  });
  test("returns the upload receipt while the client input stream remains open", async () => {
    const home = fresh(),
      data = Buffer.from("owned upload with an open input stream"),
      id = "e".repeat(32);
    const child = Bun.spawn(
      [
        process.execPath,
        cli,
        "upload",
        "--id",
        id,
        "--name",
        "owned.bin",
        "--size",
        String(data.length),
        "--sha256",
        sha256(data),
      ],
      { env: env(home), stdin: "pipe", stdout: "pipe", stderr: "pipe" },
    );
    const reader = child.stdout.getReader();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      child.stdin.write(data);
      await child.stdin.flush();
      const response = await Promise.race([
        reader.read(),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error("receipt waited for EOF")), 2000);
        }),
      ]);
      clearTimeout(timer);
      expect(response.done).toBe(false);
      const receipt = object(
        parse(
          Buffer.from(response.value || [])
            .toString()
            .trim(),
        ),
      );
      expect(receipt.sha256).toBe(sha256(data));
      expect(receipt.size).toBe(data.length);
      child.stdin.end();
      expect(await child.exited).toBe(0);
    } finally {
      clearTimeout(timer);
      reader.releaseLock();
      if (child.exitCode === null) child.kill();
      await child.exited;
    }
  });
  test("concurrent revision writes have one winner and preserve extra session fields", async () => {
    const home = fresh(),
      value = { version: 1, revision: 0, sessions: [{ ...row(), preview: "retained" }] };
    const results = await Promise.all(
      Array.from({ length: 8 }, () => command(home, ["catalog-write"], JSON.stringify(value))),
    );
    expect(results.every((r) => r.code === 0)).toBe(true);
    expect(results.filter((r) => !object(parse(r.stdout.toString())).conflict)).toHaveLength(1);
    const read = object(parse((await command(home, ["catalog-read"])).stdout.toString()));
    expect(read.revision).toBe(1);
    expect(object(array(read.sessions)[0]).preview).toBe("retained");
  });
  test("validates catalog and bounds untrusted input", async () => {
    const home = fresh();
    for (const value of [
      { version: 2, revision: 0, sessions: [] },
      { version: 1, revision: -1, sessions: [] },
      { version: 1, revision: 0, sessions: [{ id: "../escape", provider: "ply", title: "bad" }] },
    ])
      expect((await command(home, ["catalog-write"], JSON.stringify(value))).code).toBe(1);
    expect((await command(home, ["catalog-write"], "x".repeat(1048577))).code).toBe(1);
  });
  test("checksums uploads and refuses overwrite, traversal and symlinks", async () => {
    const home = fresh(),
      data = Buffer.from("owned binary data\0"),
      id = "b".repeat(32),
      args = [
        "upload",
        "--id",
        id,
        "--name",
        "image.bin",
        "--size",
        String(data.length),
        "--sha256",
        sha256(data),
      ];
    expect((await command(home, args, data)).code).toBe(0);
    expect((await command(home, args, data)).code).toBe(1);
    const result = await command(home, ["attachment-read", "--id", id, "--name", "image.bin"]);
    expect(result.code).toBe(0);
    const at = result.stdout.indexOf(10);
    expect(result.stdout.subarray(at + 1)).toEqual(data);
    expect(statSync(join(home, ".local/share/kite/uploads", id, "image.bin")).mode & 0o777).toBe(
      0o600,
    );
    expect(
      (await command(home, [...args.slice(0, 4), "../escape", ...args.slice(5)], data)).code,
    ).toBe(1);
    const bad = "c".repeat(32),
      dir = privateDir(join(home, ".local/share/kite/uploads", bad));
    symlinkSync(join(root, "outside"), join(dir, "image.bin"));
    expect(
      (await command(home, ["attachment-read", "--id", bad, "--name", "image.bin"])).code,
    ).toBe(1);
    expect(
      (
        await command(
          home,
          [
            "upload",
            "--id",
            "d".repeat(32),
            "--name",
            "bad",
            "--size",
            "4",
            "--sha256",
            "0".repeat(64),
          ],
          Buffer.from("test"),
        )
      ).code,
    ).toBe(1);
    expect(existsSync(join(home, ".local/share/kite/uploads", "d".repeat(32)))).toBe(false);
  });
});

test("discovery keeps the parent owner when a separate Codex child reports its inherited pane", async () => {
  const home = fresh(),
    pane = "hc:t1",
    parent = crypto.randomUUID(),
    childThread = crypto.randomUUID();
  const socket = join(home, "discovery.sock"),
    requests = join(home, "owner-requests");
  const owner = Bun.spawn(
    [
      process.execPath,
      resolve("packages/host/test/fixtures/discovery-owner.ts"),
      socket,
      parent,
      requests,
      "app-server",
      `unix://${socket}`,
    ],
    {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    },
  );
  let bridge: ReturnType<typeof Bun.spawn> | undefined;
  try {
    const reader = owner.stdout.getReader();
    expect((await reader.read()).done).toBe(false);
    reader.releaseLock();
    const registry = privateDir(join(home, ".local/state/kite/codex"));
    writeFileSync(
      join(registry, `${sha256(pane).slice(0, 20)}.json`),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: owner.pid,
        start_ticks: startTicks(owner.pid),
        socket,
      }),
    );
    const herdr = join(home, "herdr-core"),
      nativeRequests = join(home, "native-requests"),
      unexpectedProxy = join(home, "unexpected-proxy"),
      childAdapter = join(home, "child-adapter.ts");
    writeFileSync(
      childAdapter,
      `import {writeFileSync} from "node:fs";
writeFileSync(${JSON.stringify(unexpectedProxy)}, "child adapter was launched");
process.exit(1);
`,
    );
    writeFileSync(
      herdr,
      `#!${process.execPath}
import {appendFileSync} from "node:fs";
const request = JSON.parse(await Bun.stdin.text());
appendFileSync(${JSON.stringify(nativeRequests)}, JSON.stringify(request)+"\\n");
let result;
if(request.method==="terminal.list")result={terminals:[{address:"t1",agent:"codex",agent_status:"working",interactive_ready:true,labels:{kite_session_id:${JSON.stringify(childThread)}}}]};
else if(request.method==="terminal.send" && request.params.text==="owned marker")result={};
else throw new Error("unexpected mutation");
console.log(JSON.stringify({jsonrpc:"2.0",id:request.id,result}));
`,
    );
    chmodSync(herdr, 0o700);
    // SSH clients wait for a response before closing stdin.
    const bridgeProcess = Bun.spawn(
      [process.execPath, cli, "terminal-api", "--terminal-path", herdr],
      {
        env: env(home, { KITE_HOST_BACKEND_PATH: childAdapter }),
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
      },
    );
    bridge = bridgeProcess;
    const timer = setTimeout(() => bridgeProcess.kill(), 3000);
    try {
      bridgeProcess.stdin.write(
        `${JSON.stringify({ id: 23, method: "agent.list", params: {} })}\n`,
      );
      await bridgeProcess.stdin.flush();
      const response = object(parse(await new Response(bridgeProcess.stdout).text()));
      const agent = object(array(object(response.result).agents)[0]);
      expect(existsSync(unexpectedProxy)).toBe(false);
      expect(response.id).toBe(23);
      expect(object(agent.agent_session).value).toBe(parent);
      expect(agent.agent_status).toBe("idle");
      expect(agent.terminal_id).toBe(pane);
      expect(agent.interactive_ready).toBe(true);
      expect(agent.subagents_error).toBe(false);
      expect(array(agent.subagents)).toHaveLength(1);
      expect(object(array(agent.subagents)[0])).toMatchObject({
        parent_id: parent,
        name: "Worker",
        runtime_status: "active",
      });
      expect(await bridgeProcess.exited).toBe(0);
      bridgeProcess.stdin.end();
    } finally {
      clearTimeout(timer);
    }
    const prompt = {
      id: "owned-followup",
      method: "agent.prompt",
      params: { target: pane, text: "owned marker" },
    };
    const forwarded = await command(
      home,
      ["terminal-api", "--terminal-path", herdr],
      `${JSON.stringify(prompt)}\n`,
    );
    expect(object(parse(forwarded.stdout.toString()))).toEqual({
      id: prompt.id,
      result: { type: "ok" },
    });
    expect(
      readFileSync(nativeRequests, "utf8")
        .trim()
        .split("\n")
        .map((line) => JSON.parse(line).method),
    ).toEqual(["terminal.list", "terminal.send"]);
    expect(readFileSync(requests, "utf8").trim().split("\n")).toEqual([
      "initialize",
      "thread/loaded/list",
      "thread/read",
      "initialize",
      "thread/list",
      "initialize",
      "thread/list",
    ]);
    expect(owner.exitCode).toBeNull();
  } finally {
    if (bridge && bridge.exitCode === null) bridge.kill();
    owner.kill();
    await owner.exited;
  }
});

describe("archived Codex owner reclamation", () => {
  const cases: {
    name: string;
    release: boolean;
    loaded?: boolean;
    status?: string;
    agentStatus?: string;
    ready?: boolean;
    history?: boolean;
    archivedHistory?: boolean;
    alias?: "archived" | "active";
    paused?: boolean;
    foreign?: boolean;
    background?: "idle" | "active";
    backgroundHistory?: boolean;
    emptyHistory?: boolean;
  }[] = [
    { name: "a completed terminal client without an interactive readiness flag", release: true },
    {
      name: "only archived aliases of the same owner",
      alias: "archived",
      ready: true,
      release: true,
    },
    { name: "an unloaded thread with saved context", loaded: false, ready: true, release: true },
    {
      name: "an unloaded thread with natively archived context",
      loaded: false,
      ready: true,
      archivedHistory: true,
      release: true,
    },
    { name: "an unarchived alias", alias: "active", release: false },
    { name: "an active native thread", status: "active", ready: true, release: false },
    { name: "an unknown native status", status: "notLoaded", ready: true, release: false },
    {
      name: "an unloaded thread without saved context",
      loaded: false,
      history: false,
      release: false,
    },
    { name: "a paused terminal client", paused: true, ready: true, release: false },
    { name: "an unrelated foreground process", foreign: true, release: false },
    { name: "an active background thread", background: "active", ready: true, release: false },
    { name: "all idle, persisted native threads", background: "idle", ready: true, release: true },
    {
      name: "a background thread without saved context",
      background: "idle",
      backgroundHistory: false,
      ready: true,
      release: false,
    },
    {
      name: "an idle native thread whose terminal status stayed working",
      agentStatus: "working",
      ready: true,
      release: true,
    },
    {
      name: "an unloaded native thread whose terminal status stayed working",
      loaded: false,
      agentStatus: "working",
      ready: true,
      release: true,
    },
    {
      name: "an active native thread whose terminal status reported done",
      status: "active",
      agentStatus: "done",
      ready: true,
      release: false,
    },
    {
      name: "an unloaded thread with an empty history",
      loaded: false,
      emptyHistory: true,
      release: false,
    },
  ];
  for (const mode of cases)
    test(`${mode.release ? "releases" : "retains"} ${mode.name}`, async () => {
      const home = fresh(),
        pane = "hc:t1",
        socket = join(home, "lifecycle.sock"),
        state = join(home, "native-state.json"),
        thread = crypto.randomUUID(),
        background = crypto.randomUUID(),
        history = join(
          privateDir(join(home, ".codex", mode.archivedHistory ? "archived_sessions" : "sessions")),
          `rollout-2026-11-17T02-00-00-${thread}.jsonl`,
        ),
        context = mode.emptyHistory ? "" : "durable original provider context\n",
        record = {
          ...row("a".repeat(32), "codex"),
          pane_id: pane,
          archived: true,
          reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
        };
      if (mode.history !== false) writeFileSync(history, context);
      const backgroundHistory = join(home, ".codex/sessions", `rollout-owned-${background}.jsonl`);
      if (mode.background && mode.backgroundHistory !== false)
        writeFileSync(backgroundHistory, "durable background context\n");
      writeFileSync(
        state,
        JSON.stringify({
          threads: mode.loaded === false ? [] : mode.background ? [thread, background] : [thread],
          status: mode.status || "idle",
          background: mode.background ? { [background]: mode.background } : {},
        }),
      );
      const owner = Bun.spawn(
          [
            process.execPath,
            resolve("packages/host/test/fixtures/lifecycle-owner.ts"),
            socket,
            state,
            "app-server",
            `unix://${socket}`,
          ],
          { stdin: "ignore", stdout: "pipe", stderr: "pipe", detached: true },
        ),
        foregroundClient = Bun.spawn([process.execPath, "-e", "setInterval(()=>{},1000)"], {
          stdin: "ignore",
          stdout: "ignore",
          stderr: "ignore",
        });
      const foregroundTicks = startTicks(foregroundClient.pid),
        ownerTicks = startTicks(owner.pid);
      try {
        const reader = owner.stdout.getReader();
        expect((await reader.read()).done).toBe(false);
        reader.releaseLock();
        const registry = join(
          privateDir(join(home, ".local/state/kite/codex")),
          `${sha256(pane).slice(0, 20)}.json`,
        );
        writeFileSync(
          registry,
          JSON.stringify({ protocol: 1, pane, pid: owner.pid, start_ticks: ownerTicks, socket }),
        );
        const herdr = join(home, "herdr-core");
        writeFileSync(
          herdr,
          `#!${process.execPath}
import { readFileSync } from "node:fs";
let alive = false;
try { alive = !/\\) [ZX] /.test(readFileSync("/proc/${foregroundClient.pid}/stat", "utf8")); } catch {}
if(process.argv[2]==="get"){
  const foreground=alive?{pid:${foregroundClient.pid},name:${JSON.stringify(mode.foreign ? "bash" : "codex")},argv:["codex","--remote",${JSON.stringify(`unix://${socket}`)}]}:{pid:424242,name:"sh"};
  console.log(JSON.stringify({address:"t1",pid:424242,foreground}));
} else {
  const req=JSON.parse(await Bun.stdin.text());
  if(req.method!=="terminal.list")throw new Error("unexpected mutation");
  const terminal={address:"t1",agent:"codex",agent_status:${JSON.stringify(mode.agentStatus ?? "done")},
    ${mode.ready === undefined ? "" : `interactive_ready: ${mode.ready},`}
    agent_session:${JSON.stringify(record.reference)}};
  console.log(JSON.stringify({jsonrpc:"2.0",id:req.id,result:{terminals:alive?[terminal]:[]}}));
}
`,
        );
        chmodSync(herdr, 0o700);
        const records = [record];
        if (mode.alias)
          records.push({
            ...record,
            id: "b".repeat(32),
            archived: mode.alias === "archived",
            reference: { ...record.reference, value: crypto.randomUUID() },
          });
        expect(
          (
            await command(
              home,
              ["catalog-write"],
              JSON.stringify({ revision: 0, sessions: records }),
            )
          ).code,
        ).toBe(0);
        if (mode.paused) process.kill(foregroundClient.pid, "SIGSTOP");
        const snapshot = await command(home, ["lifecycle-facts", "--terminal-path", herdr]);
        expect(snapshot.code).toBe(0);
        const fact = array(object(parse(snapshot.stdout.toString())).facts)
          .map(object)
          .find((f) => f.session_id === record.id);
        expect(fact).toBeDefined();
        if (mode.release) expect(fact).toMatchObject({ idle: true, persisted: true });
        const result = await command(
          home,
          ["lifecycle-reap", "--terminal-path", herdr],
          JSON.stringify({ ...fact, reason: "archived" }),
        );
        expect(result.code).toBe(0);
        expect(object(parse(result.stdout.toString()))).toMatchObject({ reclaimed: mode.release });
        expect(live(owner.pid, ownerTicks || "")).toBe(!mode.release);
        expect(live(foregroundClient.pid, foregroundTicks || "")).toBe(!mode.release);
        expect(existsSync(registry)).toBe(!mode.release);
        expect(
          JSON.parse(readFileSync(join(home, ".local/share/kite/sessions.json"), "utf8")).sessions,
        ).toEqual(records);
        if (mode.history !== false) expect(readFileSync(history, "utf8")).toBe(context);
        if (mode.background && mode.backgroundHistory !== false)
          expect(readFileSync(backgroundHistory, "utf8")).toBe("durable background context\n");
      } finally {
        if (mode.paused && live(foregroundClient.pid, foregroundTicks || ""))
          process.kill(foregroundClient.pid, "SIGCONT");
        if (foregroundClient.exitCode === null) foregroundClient.kill();
        if (owner.exitCode === null) owner.kill();
        await Promise.all([owner.exited, foregroundClient.exited]);
      }
    });
});

describe("explicit owner termination", () => {
  for (const mode of [
    "bound",
    "unbound",
    "shared",
    "foreign-terminal",
    "detached",
    "detached-alias",
    "shared-pane",
    "unknown-thread",
    "reloaded-thread",
  ])
    test(mode === "foreign-terminal"
      ? "an unrelated terminal foreground is never signalled"
      : mode === "shared"
        ? "a shared loaded backend and its tools are retained"
        : [
              "detached",
              "detached-alias",
              "shared-pane",
              "unknown-thread",
              "reloaded-thread",
            ].includes(mode)
          ? `deletion of a reused pane verifies native thread ownership: ${mode}`
          : `deletion stops a real ${mode} owner and its stubborn tool before removing the record`, async () => {
      const shared = mode === "shared",
        detached = mode === "detached" || mode === "detached-alias",
        reused = detached || ["shared-pane", "unknown-thread", "reloaded-thread"].includes(mode),
        retained = shared || mode === "foreign-terminal" || reused,
        rejected = retained && !detached;
      const home = fresh(),
        path = privateDir(join(home, "owner")),
        socket = join(path, "backend.sock"),
        thread = crypto.randomUUID(),
        peerThread = crypto.randomUUID(),
        pane = "hc:t1";
      const owner = Bun.spawn(
        [
          process.execPath,
          resolve("packages/host/test/fixtures/deletion-owner.ts"),
          socket,
          JSON.stringify(
            shared || mode === "shared-pane"
              ? [thread, peerThread]
              : mode === "unknown-thread"
                ? [crypto.randomUUID()]
                : reused
                  ? [peerThread]
                  : [thread],
          ),
          path,
          "app-server",
          `unix://${socket}`,
          mode === "reloaded-thread" ? "idle" : "",
        ],
        { detached: true, stdin: "ignore", stdout: "pipe", stderr: "pipe" },
      );
      let toolPid = 0,
        toolTicks: string | undefined;
      try {
        const reader = owner.stdout.getReader();
        expect((await reader.read()).done).toBe(false);
        reader.releaseLock();
        toolPid = Number(object(parse(readFileSync(join(path, "tool.json"), "utf8"))).pid);
        toolTicks = startTicks(toolPid);
        const ticks = startTicks(owner.pid);
        check(ticks && toolTicks, "owned process identity unavailable");
        const registry = privateDir(join(home, ".local/state/kite/codex"));
        writeFileSync(
          join(registry, `${sha256(pane).slice(0, 20)}.json`),
          JSON.stringify({ protocol: 1, pane, pid: owner.pid, start_ticks: ticks, socket }),
        );
        if (mode === "detached-alias")
          writeFileSync(
            join(registry, `${sha256("hc:other").slice(0, 20)}.json`),
            JSON.stringify({
              protocol: 1,
              pane: "hc:other",
              pid: owner.pid,
              start_ticks: ticks,
              socket,
            }),
          );
        const herdr = join(home, "herdr-core");
        writeFileSync(
          herdr,
          `#!${process.execPath}
if(process.argv[2]==="get")console.log(JSON.stringify({address:"t1",pid:123,foreground:{pid:${mode === "foreign-terminal" ? owner.pid : 123},name:"unrelated"}}));
else {
 const r=JSON.parse(await Bun.stdin.text());
 if(r.method!=="terminal.list")throw new Error("unexpected mutation");
 console.log(JSON.stringify({jsonrpc:"2.0",id:r.id,result:{terminals:[{address:"t1",agent:"codex",labels:{kite_session_id:${JSON.stringify(thread)}}}]}}));
}
`,
        );
        chmodSync(herdr, 0o700);
        const saved = {
          ...row("a".repeat(32), "codex"),
          pane_id: pane,
          reference:
            mode === "unbound"
              ? null
              : { source: "kite:codex", agent: "codex", kind: "id", value: thread },
        };
        const peers = reused
          ? [
              {
                ...row("b".repeat(32), "codex"),
                archived: true,
                pane_id: mode === "detached-alias" ? "hc:other" : pane,
                reference: { source: "kite:codex", agent: "codex", kind: "id", value: peerThread },
              },
            ]
          : [];
        expect(
          (
            await command(
              home,
              ["catalog-write"],
              JSON.stringify({ revision: 0, sessions: [saved, ...peers] }),
            )
          ).code,
        ).toBe(0);
        const deleted = await command(home, [
          "session-delete",
          "--id",
          saved.id,
          "--terminal-path",
          herdr,
        ]);
        expect(deleted.code).toBe(rejected ? 1 : 0);
        expect(live(owner.pid, ticks)).toBe(retained);
        expect(live(toolPid, toolTicks)).toBe(retained);
        const catalog = object(parse((await command(home, ["catalog-read"])).stdout.toString()));
        expect(array(catalog.sessions)).toEqual(rejected ? [saved, ...peers] : peers);
        if (detached) {
          const stale = await command(
            home,
            ["catalog-write"],
            JSON.stringify({
              revision: catalog.revision,
              sessions: [saved, ...peers],
            }),
          );
          expect(object(parse(stale.stdout.toString())).sessions).toEqual(peers);
        }
        if (mode === "unbound") {
          const rediscovery = {
            ...saved,
            id: "b".repeat(64),
            reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
          };
          const write = await command(
            home,
            ["catalog-write"],
            JSON.stringify({ revision: catalog.revision, sessions: [rediscovery] }),
          );
          expect(object(parse(write.stdout.toString())).sessions).toEqual([]);
        }
      } finally {
        if (toolPid && toolTicks && live(toolPid, toolTicks)) process.kill(toolPid, "SIGKILL");
        owner.kill("SIGKILL");
        await owner.exited;
      }
    }, 15000);
});
for (const provider of ["dsh", "ply"] as const)
  describe(`${provider} native protocol owner`, () => {
    test("owns one session, carries images, queues turns, restores approvals and cancels native work", async () => {
      const home = fresh(),
        health = Bun.serve({
          port: 0,
          hostname: "127.0.0.1",
          fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
        });
      const upper = provider.toUpperCase(),
        extra: NodeJS.ProcessEnv = {
          DEEPSEEK_API_KEY: "owned-fixture",
          [`KITE_ENABLE_${upper}`]: "1",
          [`KITE_${upper}_COMMAND`]: JSON.stringify([process.execPath, fixture, provider]),
          [`KITE_${upper}_MODEL`]: "fixture-model",
          [`KITE_${upper}_PROVIDER`]: "fixture",
          [`KITE_${upper}_HEALTH_URL`]: `http://127.0.0.1:${health.port}/models`,
        };
      let ownerPid: number | undefined;
      const rpcs: RpcProcess[] = [];
      try {
        expect(
          (
            await command(
              home,
              ["catalog-write"],
              JSON.stringify({ version: 1, revision: 0, sessions: [row(undefined, provider)] }),
            )
          ).code,
        ).toBe(0);
        const opens = await Promise.all(
          Array.from({ length: 3 }, () =>
            command(
              home,
              ["session-open", "--id", "a".repeat(32), "--terminal-path", "unused"],
              undefined,
              extra,
            ),
          ),
        );
        for (const r of opens) expect(r.code, r.stderr.toString()).toBe(0);
        const agent = object(object(parse(string(opens[0]?.stdout.toString()))).agent),
          thread = string(object(agent.agent_session).value),
          path = join(home, "harnesses", thread);
        ownerPid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
        for (const result of opens)
          expect(object(object(parse(result.stdout.toString())).agent).pane_id).toBe(agent.pane_id);
        const rpc = () => {
          const instance = new RpcProcess(
            [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
            home,
            () => {},
            () => {},
            env(home, extra),
          );
          rpcs.push(instance);
          return instance;
        };
        const client = rpc();
        await client.call("initialize", {});
        const model = string(
          object(array(object(await client.call("model/list", {})).data)[0]).model,
        );
        const turn = async (text: string) =>
          client.call("turn/start", {
            threadId: thread,
            model,
            effort: "high",
            input: [{ type: "text", text }],
          });
        expect(
          object(await client.call("thread/resume", { threadId: thread })).thread,
        ).toBeDefined();
        await expect(
          client.call("thread/resume", { threadId: crypto.randomUUID() }),
        ).rejects.toBeInstanceOf(Error);
        const first = object(object(await turn("wait then approve")).turn);
        const currentTurn = object(
          await client.call("thread/turns/list", {
            threadId: thread,
            limit: 1,
            itemsView: "notLoaded",
            sortDirection: "desc",
          }),
        );
        expect(currentTurn.data).toEqual([{ id: first.id, status: "inProgress", items: [] }]);
        await expect(
          client.call("turn/interrupt", { threadId: thread, turnId: "expired-turn" }),
        ).rejects.toBeInstanceOf(Error);
        await turn("second queued input");
        await waitStatus(path, "blocked");
        client.close();
        expect(await listening(join(path, "owner.sock"))).toBe(true);
        // Reconnect with matching native identity and respond only to a live approval.
        let permission: Json | undefined;
        const reconnect = new RpcProcess(
          [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
          home,
          () => {},
          (value) => {
            permission = json(value);
          },
          env(home, extra),
        );
        rpcs.push(reconnect);
        await reconnect.call("initialize", {});
        await reconnect.call("thread/resume", { threadId: thread });
        for (let i = 0; i < 100 && !permission; i++) await sleep(20);
        check(permission, "approval not restored");
        const request = object(permission);
        check(typeof request.id === "string", "permission identity missing");
        expect(object(request.params).command).toBe("df -h\nfree -h");
        expect(object(request.params).toolName).toBe("bash");
        expect(object(request.params).reason).toBeUndefined();
        reconnect.write({ id: request.id, result: { decision: "accept" } });
        await reconnect.call("turn/interrupt", { threadId: thread, turnId: first.id });
        await waitStatus(path, "cancelled");
        expect(
          object(await reconnect.call("thread/turns/list", { threadId: thread, limit: 1 })).data,
        ).toEqual([{ id: first.id, status: "interrupted", items: [] }]);
        // A new normal turn succeeds after cancellation and carries native image bytes.
        const image = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10, 0]),
          uploadId = "e".repeat(32);
        expect(
          (
            await command(
              home,
              [
                "upload",
                "--id",
                uploadId,
                "--name",
                "owned.png",
                "--size",
                String(image.length),
                "--sha256",
                sha256(image),
              ],
              image,
            )
          ).code,
        ).toBe(0);
        await reconnect.call("turn/start", {
          threadId: thread,
          model,
          effort: "high",
          input: [
            { type: "text", text: "owned image" },
            {
              type: "localImage",
              path: join(home, ".local/share/kite/uploads", uploadId, "owned.png"),
            },
          ],
        });
        await waitStatus(path, "done");
        const history = readFileSync(join(path, "history.jsonl"), "utf8");
        expect(history).toContain("pixels");
        expect(history).toContain("function_call_output");
        expect(history).not.toContain("owned-fixture");
        await expect(
          reconnect.call("turn/start", {
            threadId: thread,
            model,
            effort: "high",
            sessionSettings: { approval_mode: "invalid" },
            input: [{ type: "text", text: "invalid policy must not execute" }],
          }),
        ).rejects.toBeInstanceOf(Error);
        await reconnect.call("turn/start", {
          threadId: thread,
          model,
          effort: "high",
          input: [{ type: "text", text: "delay queued first" }],
          sessionSettings: { approval_mode: "ask" },
        });
        await reconnect.call("turn/start", {
          threadId: thread,
          model,
          effort: "high",
          input: [{ type: "text", text: "queued second completed" }],
          sessionSettings: { approval_mode: "bypass" },
        });
        await waitStatus(path, "done");
        const queuedHistory = readFileSync(join(path, "history.jsonl"), "utf8");
        expect(queuedHistory).toMatch(/native-\d+:queued second completed/);
        expect(queuedHistory).toContain("delay queued first:text:policy-ask");
        expect(queuedHistory).toContain("queued second completed:text:policy-bypass");
        expect(queuedHistory).not.toContain("invalid policy must not execute");
        const configuration = object(object(await reconnect.call("config/read", {})).config);
        expect(object(array(configuration.session_settings)[0]).currentValue).toBe("bypass");
        const previousOwner = ownerPid;
        check(previousOwner, "owner missing");
        process.kill(previousOwner, "SIGTERM");
        for (
          let i = 0;
          i < 100 && ((await listening(join(path, "owner.sock"))) || startTicks(previousOwner));
          i++
        )
          await sleep(20);
        const restored = await command(
          home,
          ["session-open", "--id", "a".repeat(32), "--terminal-path", "unused"],
          undefined,
          extra,
        );
        expect(restored.code, restored.stderr.toString()).toBe(0);
        expect(object(object(parse(restored.stdout.toString())).agent).pane_id).toBe(agent.pane_id);
        ownerPid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
        expect(ownerPid).not.toBe(previousOwner);
        const resumed = rpc();
        await resumed.call("initialize", {});
        const lease = tryLock(join(path, "owner.lock"));
        check(lease, "owner lease unavailable");
        let accepted = false;
        const submission = resumed
          .call("turn/start", {
            threadId: thread,
            model,
            effort: "high",
            input: [{ type: "text", text: "restored owned context" }],
          })
          .then((value) => {
            accepted = true;
            return value;
          });
        try {
          await sleep(30);
          expect(accepted).toBe(false);
        } finally {
          lease();
        }
        await submission;
        await waitStatus(path, "done");
        expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain(
          "restored owned context",
        );
      } finally {
        for (const rpc of rpcs) rpc.close();
        if (ownerPid)
          try {
            process.kill(ownerPid, "SIGTERM");
          } catch {
            /* already gone */
          }
        health.stop(true);
      }
    }, 15000);
  });
test("a native startup timeout reaches the session-open caller", async () => {
  const home = fresh(),
    id = "a".repeat(32);
  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
      )
    ).code,
  ).toBe(0);
  const opened = await command(
    home,
    ["session-open", "--id", id, "--terminal-path", "unavailable"],
    undefined,
    {
      KITE_ENABLE_ANTIGRAVITY: "1",
      KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
        process.execPath,
        "-e",
        "setInterval(() => {}, 1000);",
      ]),
    },
  );
  expect(opened.code).toBe(1);
  expect(opened.stderr.toString()).toContain(
    "Timed out waiting for antigravity during session initialization",
  );
  const deleted = await command(home, [
    "session-delete",
    "--id",
    id,
    "--terminal-path",
    "unavailable",
  ]);
  expect(deleted.code, deleted.stderr.toString()).toBe(0);
  expect(object(parse(deleted.stdout.toString())).sessions).toEqual([]);
}, 25_000);
test("Antigravity can open a session when the provider takes longer than 30 seconds", async () => {
  const home = fresh(),
    id = "a".repeat(32),
    thread = newHarnessThread(id),
    stateFile = join(home, "harnesses", thread, "state.json");
  try {
    const opened = await command(
      home,
      ["session-create-open", "--terminal-path", "none"],
      JSON.stringify({ id, provider: "antigravity", cwd: home }),
      {
        KITE_ENABLE_ANTIGRAVITY: "1",
        KITE_FIXTURE_AGY_SIGNED_IN: "1",
        KITE_FIXTURE_AGY_SESSION_NEW_DELAY_MS: "31000",
        KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
          process.execPath,
          resolve("packages/host/test/fixtures/antigravity.ts"),
        ]),
      },
    );
    expect(opened.code, opened.stderr.toString()).toBe(0);
    const agent = object(object(parse(opened.stdout.toString())).agent);
    expect(agent.agent_session).toMatchObject({ agent: "antigravity", value: thread });
  } finally {
    if (existsSync(stateFile)) {
      const state = object(parse(readFileSync(stateFile, "utf8")));
      const pid = Number(state.pid);
      if (pid > 1 && startTicks(pid) === state.start_ticks) process.kill(pid, "SIGTERM");
    }
  }
}, 45_000);
test("Antigravity discovery stays passive and authenticated opens restore the same conversation", async () => {
  const home = fresh(),
    id = "a".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  const signedIn = {
    ...configured,
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_FIXTURE_AGY_SLOW_LOGIN: "1",
  };
  const scan = async (extra: NodeJS.ProcessEnv) => {
    const result = await command(home, ["harness-scan"], undefined, extra);
    expect(result.code, result.stderr.toString()).toBe(0);
    return array(object(parse(result.stdout.toString())).providers).map(object);
  };
  const provider = "antigravity";
  expect(
    (await scan({ ...configured, KITE_ENABLE_ANTIGRAVITY: "0" })).some(
      (row) => row.id === provider,
    ),
  ).toBe(false);
  expect(
    (
      await scan({
        ...configured,
        KITE_ANTIGRAVITY_COMMAND: JSON.stringify([join(home, "missing-agy")]),
      })
    ).some((row) => row.id === provider),
  ).toBe(false);
  expect((await scan(configured)).some((row) => row.id === provider)).toBe(true);
  expect((await scan(signedIn)).find((row) => row.id === provider)).toMatchObject({
    managed_chat: true,
    models: true,
    attachments: true,
    usage: true,
    release: true,
    terminal: false,
  });
  const trace = join(home, "agy-fixture-methods");
  expect(existsSync(join(home, "agy-fixture-launches"))).toBe(false);
  const created = await command(
    home,
    ["catalog-write"],
    JSON.stringify({
      revision: 0,
      sessions: [{ ...row(id, provider), title: "", automatic_title: true }],
    }),
  );
  expect(created.code).toBe(0);
  const open = (extra = signedIn) =>
    command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, extra);
  const unauthenticated = await open({ ...signedIn, KITE_FIXTURE_AGY_SIGNED_IN: "0" });
  expect(unauthenticated.code).not.toBe(0);
  expect(readFileSync(trace, "utf8").trim().split("\n")).toEqual(["initialize", "session/new"]);
  const reference = (value: Awaited<ReturnType<typeof open>>) => {
    expect(value.code, value.stderr.toString()).toBe(0);
    return object(object(object(parse(value.stdout.toString())).agent).agent_session);
  };
  const [first, second] = await Promise.all([open(), open()]);
  const ref = reference(first);
  expect(reference(second)).toEqual(ref);
  expect(ref).toMatchObject({ agent: provider, source: "kite:harness", kind: "id" });
  const thread = string(ref.value),
    path = join(home, "harnesses", thread);
  const currentPid = () =>
    Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
  let pid = currentPid();
  let permission: import("@kite/protocol").RpcMessage | undefined;
  const client = () =>
    new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      () => {},
      (message) => {
        permission = message;
      },
      env(home, signedIn),
    );
  let rpc = client();
  const prompt = (text: string, toolPermission?: string) =>
    rpc.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      sessionSettings: {
        mode: "plan",
        ...(toolPermission ? { tool_permission: toolPermission } : {}),
      },
      input: [{ type: "text", text }],
    });
  try {
    await rpc.call("initialize", {});
    const models = array(object(await rpc.call("model/list", {})).data).map(object);
    expect(models.find((model) => model.model === "gemini-flash")).toMatchObject({
      inputModalities: ["text", "image"],
      supportedReasoningEfforts: [
        { reasoningEffort: "medium", description: "medium" },
        { reasoningEffort: "high", description: "high" },
      ],
    });
    const config = object(object(await rpc.call("config/read", {})).config);
    expect(config.session_settings).toMatchObject([
      { id: "mode", currentValue: "default" },
      { id: "tool_permission", currentValue: "turbo" },
    ]);
    await prompt("approve", "default");
    await waitStatus(path, "blocked");
    for (let i = 0; !permission && i < 100; i++) await sleep(20);
    check(permission, "permission not delivered");
    expect(object(permission.params).command).toBe("printf kite-fixture");
    const named = await command(home, ["catalog-read"]);
    expect(object(parse(named.stdout.toString())).sessions).toMatchObject([
      { id, title: "检查工具审批流程", automatic_title: false },
    ]);
    const permissionId = string(permission.id);
    rpc.write({ id: permissionId, result: { decision: "decline" } });
    await waitStatus(path, "done");
    const saved = object(parse(readFileSync(join(path, "native.json"), "utf8")));
    expect(saved).toMatchObject({ hasHistory: true, restorable: true, toolPermission: "default" });
    expect(saved.sessionId).toBe(readFileSync(join(home, "agy-fixture-session"), "utf8"));
    const lifecycle = await command(
      home,
      ["lifecycle-facts", "--terminal-path", "unused"],
      undefined,
      signedIn,
    );
    expect(lifecycle.code).toBe(0);
    expect(array(object(parse(lifecycle.stdout.toString())).facts)).toMatchObject([
      { session_id: id, idle: true, persisted: true },
    ]);
    const history = await command(
      home,
      ["history", "--provider", "antigravity", "--thread", thread],
      undefined,
      signedIn,
    );
    expect(history.code).toBe(0);
    const headerEnd = history.stdout.indexOf(10, history.stdout.indexOf(10) + 1);
    const transcript = gunzipSync(history.stdout.subarray(headerEnd + 1)).toString();
    expect(transcript).toMatch(
      /Checking[\s\S]*"type":"function_call"[\s\S]*Denied once[\s\S]*Continued/,
    );
    expect(transcript).toContain('"exitCode":1');
    expect(transcript).not.toContain("PRIVATE_FIXTURE_THOUGHT");
    const turn = object(object(await prompt("cancel")).turn);
    for (let i = 0; i < 100; i++) {
      if (readFileSync(trace, "utf8").match(/^session\/prompt$/gm)?.length === 2) break;
      await sleep(20);
    }
    await rpc.call("turn/interrupt", { threadId: thread, turnId: turn.id });
    await waitStatus(path, "cancelled");
    expect(readFileSync(trace, "utf8")).toContain("session/cancel");
    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    expect(reference(await open())).toEqual(ref);
    pid = currentPid();
    rpc = client();
    await rpc.call("initialize", {});
    await prompt("continue");
    await waitStatus(path, "done");
    expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain(
      "Restored true gemini-flash high plan",
    );
    const methods = readFileSync(trace, "utf8").trim().split("\n");
    expect(methods.filter((method) => method === "session/new")).toHaveLength(2);
    expect(methods.filter((method) => method === "session/resume")).toHaveLength(2);
    const sessionCalls = readFileSync(join(home, "agy-fixture-sessions"), "utf8")
      .trim()
      .split("\n")
      .map((line) => object(parse(line)));
    expect(sessionCalls.filter((call) => call.method === "session/new")).toHaveLength(1);
    expect(sessionCalls.length).toBeGreaterThanOrEqual(3);
    for (const call of sessionCalls) {
      const params = object(call.params);
      expect(object(object(object(params._meta).antigravity).systemPrompt).append).toContain(
        "Kite-managed session",
      );
      const servers = array(params.mcpServers).map(object);
      if (servers.length > 0) {
        expect(servers.map((server) => server.name)).toEqual(["kite", "kite_acp"]);
        for (const server of servers) {
          expect(array(server.env).map(object)).toContainEqual({
            name: "KITE_SESSION_ID",
            value: id,
          });
        }
      }
    }
  } finally {
    rpc.close();
    if (startTicks(pid)) process.kill(pid, "SIGTERM");
  }
}, 15000);
test("Antigravity Turbo defaults on and preserves context, queued permissions and cold-start policy", async () => {
  const home = fresh(),
    id = "b".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
      )
    ).code,
  ).toBe(0);
  const open = () =>
    command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, configured);
  const opened = await open();
  expect(opened.code, opened.stderr.toString()).toBe(0);
  const reference = object(object(object(parse(opened.stdout.toString())).agent).agent_session);
  const thread = string(reference.value),
    path = join(home, "harnesses", thread);
  const state = () => object(parse(readFileSync(join(path, "state.json"), "utf8")));
  const saved = () => object(parse(readFileSync(join(path, "native.json"), "utf8")));
  const launches = () =>
    readFileSync(join(home, "agy-fixture-launches"), "utf8")
      .trim()
      .split("\n")
      .map((line) => object(parse(line)));
  const permissions: import("@kite/protocol").RpcMessage[] = [];
  const client = () =>
    new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      () => {},
      (message) => permissions.push(message),
      env(home, configured),
    );
  let rpc = client(),
    pid = Number(state().pid);
  const prompt = (toolPermission?: string) =>
    rpc.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      sessionSettings: {
        mode: "plan",
        ...(toolPermission ? { tool_permission: toolPermission } : {}),
      },
      input: [{ type: "text", text: "approve" }],
    });
  try {
    await rpc.call("initialize", {});
    await expect(prompt("invalid")).rejects.toThrow();
    expect(launches()).toHaveLength(1);
    expect(launches()[0]?.turbo).toBe(true);
    const nativeId = saved().sessionId;
    await prompt();
    await waitStatus(path, "done");
    expect(permissions).toHaveLength(0);
    expect(saved()).toMatchObject({
      sessionId: nativeId,
      toolPermission: "turbo",
      restorable: true,
    });
    expect(Number(state().pid)).toBe(pid);
    expect(launches().map((launch) => launch.turbo)).toEqual([true]);

    await prompt("default");
    await waitStatus(path, "blocked");
    for (let i = 0; !permissions.length && i < 100; i++) await sleep(20);
    expect(permissions).toHaveLength(1);
    expect(startTicks(Number(launches()[0]?.pid))).toBeUndefined();
    // A queued Turbo turn must not approve the current turn's pending request.
    await prompt("turbo");
    expect(state().status).toBe("blocked");
    expect(launches().map((launch) => launch.turbo)).toEqual([true, false]);
    rpc.write({ id: permissions[0]?.id ?? null, result: { decision: "decline" } });
    await waitStatus(path, "done");
    expect(permissions).toHaveLength(1);
    expect(saved()).toMatchObject({ sessionId: nativeId, toolPermission: "turbo" });
    const history = readFileSync(join(path, "history.jsonl"), "utf8");
    expect(history.match(/Turbo tool ran/g)).toHaveLength(2);
    expect(history).toContain("Denied once");

    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    const restored = await open();
    expect(restored.code, restored.stderr.toString()).toBe(0);
    expect(object(object(object(parse(restored.stdout.toString())).agent).agent_session)).toEqual(
      reference,
    );
    pid = Number(state().pid);
    rpc = client();
    await rpc.call("initialize", {});
    await prompt();
    await waitStatus(path, "done");
    expect(permissions).toHaveLength(1);
    expect(saved().sessionId).toBe(nativeId);
    expect(launches().map((launch) => launch.turbo)).toEqual([true, false, true, true]);
    const methods = readFileSync(join(home, "agy-fixture-methods"), "utf8");
    expect(methods.match(/^session\/new$/gm)).toHaveLength(1);
    expect(methods.match(/^session\/resume$/gm)).toHaveLength(3);
    // Refuse to reopen a missing native context as a fresh, privileged session.
    rmSync(join(home, "agy-fixture-session"));
    await prompt("default");
    await waitStatus(path, "failed");
    expect(saved().sessionId).toBe(nativeId);
    expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain("Denied once");
    const failedMethods = readFileSync(join(home, "agy-fixture-methods"), "utf8");
    expect(failedMethods.match(/^session\/new$/gm)).toHaveLength(1);
    expect(failedMethods.match(/^session\/prompt$/gm)).toHaveLength(4);
  } finally {
    rpc.close();
    if (startTicks(pid)) process.kill(pid, "SIGTERM");
  }
}, 15000);
test("the host reports Codex and Antigravity quotas without session or turn RPCs", async () => {
  const home = fresh();
  const bin = privateDir(join(home, "bin"));
  writeFileSync(
    join(bin, "codex"),
    `#!${process.execPath}
import { createInterface } from "node:readline";
for await (const line of createInterface({ input: process.stdin })) {
  const msg = JSON.parse(line);
  let result;
  switch (msg.method) {
    case "initialize": result = {}; break;
    case "initialized": continue;
    case "account/read":
      if (msg.params.refreshToken !== false) throw new Error("expected read-only account request");
      result = { account: { type: "chatgpt", planType: "pro", email: "private@example.invalid" } };
      break;
    case "account/rateLimits/read":
      result = { rateLimits: { limitId: "codex", primary: { usedPercent: 25 } } };
      break;
    default: throw new Error("unexpected session or model operation");
  }
  console.log(JSON.stringify({ id: msg.id, result }));
}`,
    { mode: 0o700 },
  );
  const result = await command(home, ["account-usage"], undefined, {
    PATH: bin,
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_FIXTURE_AGY_USAGE_MODE: "ready",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
      "acp",
    ]),
  });
  expect(result.code, result.stderr.toString()).toBe(0);
  const output = result.stdout.toString();
  expect(output).not.toContain("private@example.invalid");
  const [codex, antigravity] = array(parse(output));
  expect(codex).toMatchObject({
    provider: "codex",
    account: { account: { type: "chatgpt", planType: "pro" } },
    limits: { rateLimits: { primary: { usedPercent: 25 } } },
  });
  expect(antigravity).toMatchObject({
    provider: "antigravity",
    account: { account: { type: "antigravity" } },
    limits: { buckets: expect.any(Array) },
  });
  expect(existsSync(join(home, "agy-fixture-session"))).toBe(false);
}, 10000);

test("Antigravity exposes read-only quota buckets and unavailable auth states", async () => {
  const runCase = async (mode: string) => {
    const home = fresh(),
      id = "c".repeat(32);
    const configured = {
      KITE_ENABLE_ANTIGRAVITY: "1",
      KITE_FIXTURE_AGY_SIGNED_IN: "1",
      KITE_FIXTURE_AGY_USAGE_MODE: mode,
      KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
        process.execPath,
        resolve("packages/host/test/fixtures/antigravity.ts"),
      ]),
    };
    expect(
      (
        await command(
          home,
          ["catalog-write"],
          JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
        )
      ).code,
    ).toBe(0);
    const opened = await command(
      home,
      ["session-open", "--id", id, "--terminal-path", "unused"],
      undefined,
      configured,
    );
    expect(opened.code, opened.stderr.toString()).toBe(0);
    const thread = string(
      object(object(object(parse(opened.stdout.toString())).agent).agent_session).value,
    );
    const path = join(home, "harnesses", thread);
    const pid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
    const rpc = new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      () => {},
      () => {},
      env(home, configured),
    );
    try {
      await rpc.call("initialize", {});
      const account = object(await rpc.call("account/read", { refreshToken: false }));
      expect(account).toMatchObject({
        account: { type: "antigravity" },
        requiresOpenaiAuth: false,
      });
      const limits = await rpc.call("account/rateLimits/read", {});
      return object(limits);
    } finally {
      rpc.close();
      if (startTicks(pid)) process.kill(pid, "SIGTERM");
    }
  };

  const ready = await runCase("ready");
  expect(ready.buckets).toEqual([
    {
      limitId: "gemini",
      limitName: "Gemini Models",
      primary: { usedPercent: 60, windowDurationMins: 300, resetsAt: 1795439714 },
      secondary: { usedPercent: 18, windowDurationMins: 10080, resetsAt: 1796026514 },
    },
    {
      limitId: "3p",
      limitName: "Claude and GPT models",
      primary: { usedPercent: 100, windowDurationMins: 300, resetsAt: 1795456532 },
      secondary: { usedPercent: 0, windowDurationMins: 10080, resetsAt: 1796043332 },
      rateLimitReachedType: "quota_exhausted",
    },
    {
      limitId: "gemini-argon-wtu",
      limitName: "Gemini 4 Argon",
      primary: { usedPercent: 0, windowDurationMins: 10080, resetsAt: 1796043332 },
    },
  ]);

  expect(await runCase("api_key")).toMatchObject({ unavailable: "unsupportedAuth" });
  expect(await runCase("signed_out")).toMatchObject({ unavailable: "noAccount" });
  await expect(runCase("fail")).rejects.toThrow();
}, 15000);

test("Antigravity exposes skills, tier, diff tool output, effort labels and session/load recovery beyond session/list", async () => {
  const home = fresh(),
    id = "d".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_FIXTURE_AGY_ENABLE_LOAD: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  const scan = await command(home, ["harness-scan"], undefined, configured);
  expect(scan.code, scan.stderr.toString()).toBe(0);
  expect(
    array(object(parse(scan.stdout.toString())).providers).find(
      (entry) => object(entry).id === "antigravity",
    ),
  ).toMatchObject({ id: "antigravity", skills: true, usage: true });
  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
      )
    ).code,
  ).toBe(0);
  const open = (extra: Record<string, string> = {}) =>
    command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, {
      ...configured,
      ...extra,
    });
  const opened = await open();
  expect(opened.code, opened.stderr.toString()).toBe(0);
  const thread = string(
    object(object(object(parse(opened.stdout.toString())).agent).agent_session).value,
  );
  const path = join(home, "harnesses", thread);
  const currentPid = () =>
    Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
  let pid = currentPid();
  const client = (extra: Record<string, string> = {}) =>
    new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      () => {},
      () => {},
      env(home, { ...configured, ...extra }),
    );
  let rpc = client();
  try {
    await rpc.call("initialize", {});
    const account = object(await rpc.call("account/read", { refreshToken: false }));
    expect(account).toMatchObject({
      account: { type: "antigravity", planType: "Google AI Ultra" },
      requiresOpenaiAuth: false,
    });
    const models = array(object(await rpc.call("model/list", {})).data).map(object);
    expect(models.find((model) => model.model === "claude-opus-5-5")).toMatchObject({
      defaultReasoningEffort: "low",
      supportedReasoningEfforts: [
        { reasoningEffort: "low", description: "Low" },
        { reasoningEffort: "medium", description: "Medium" },
        { reasoningEffort: "high", description: "High" },
      ],
    });
    expect(models.find((model) => model.model === "gemini-flash")).toMatchObject({
      defaultReasoningEffort: "medium",
    });
    const skills = object(await rpc.call("skills/list", { cwds: [root, home], forceReload: true }));
    expect(skills).toEqual({
      data: [
        {
          cwd: root,
          skills: [
            {
              name: "compact",
              description: "Compact the conversation",
              path: "/compact",
              enabled: true,
            },
            {
              name: "kite",
              description: "Operate a Kite host",
              path: "/kite",
              enabled: true,
            },
          ],
          errors: [],
        },
        {
          cwd: home,
          skills: [],
          errors: [{ message: "skills are only available for the session working directory" }],
        },
      ],
    });

    await rpc.call("turn/start", {
      threadId: thread,
      model: "claude-opus-5-5",
      effort: "medium",
      input: [
        { type: "text", text: "$kite\n\ncheck host" },
        { type: "skill", name: "kite", path: "/kite" },
      ],
    });
    await waitStatus(path, "done");
    const prompts = readFileSync(join(home, "agy-fixture-prompts"), "utf8")
      .trim()
      .split("\n")
      .map((line) => array(parse(line)));
    expect(prompts[0]).toEqual([{ type: "text", text: "/kite\n\ncheck host" }]);
    expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain("$kite\\n\\ncheck host");

    await rpc.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      input: [{ type: "text", text: "diff" }],
    });
    await waitStatus(path, "done");
    const history = readFileSync(join(path, "history.jsonl"), "utf8");
    expect(history).toContain('"name":"edit"');
    expect(history).toContain('"title":"Edit README.md"');
    expect(history).toContain('"kind":"edit"');
    expect(history).not.toContain("second line should not bloat tool name");
    expect(history).toContain("--- README.md\\n- before\\n+ after");

    // Cold-start recovery when the older session is omitted from session/list uses session/load.
    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    const recovered = await open({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" });
    expect(recovered.code, recovered.stderr.toString()).toBe(0);
    pid = currentPid();
    rpc = client({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" });
    await rpc.call("initialize", {});
    await rpc.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      sessionSettings: { tool_permission: "default" },
      input: [{ type: "text", text: "continue" }],
    });
    await waitStatus(path, "done");
    const afterLoad = readFileSync(join(path, "history.jsonl"), "utf8");
    expect(afterLoad).toContain("Restored true gemini-flash high default");
    expect(afterLoad).not.toContain("REPLAYED_HISTORY_SHOULD_NOT_EMIT");
    const methods = readFileSync(join(home, "agy-fixture-methods"), "utf8");
    expect(methods).toContain("session/load");
    expect(methods).toContain("session/close");

    // A genuinely missing native session still fails cold-start even when session/load is enabled.
    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    rmSync(join(home, "agy-fixture-session"));
    const missing = await open({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" });
    expect(missing.code).not.toBe(0);
  } finally {
    rpc.close();
    if (startTicks(pid)) process.kill(pid, "SIGTERM");
  }
}, 15000);
async function waitStatus(path: string, status: string): Promise<void> {
  for (let i = 0; i < 300; i++) {
    if (object(parse(readFileSync(join(path, "state.json"), "utf8"))).status === status) return;
    await sleep(20);
  }
  throw new Error(`missing status ${status}: ${readFileSync(join(path, "state.json"), "utf8")}`);
}

test("isolated network ACP resumes one native turn, routes a decision through the immediate parent and preserves future records", async () => {
  const home = fresh(),
    cwd = privateDir(join(home, "project"));
  const catalogFile = join(privateDir(join(home, ".local/share/kite")), "sessions.json");
  const foreign = {
    ...row("f".repeat(32), "future_provider"),
    additional: { opaque: [null, 42, "keep"] },
  };
  // A verified caller outside the serving workspace. No node socket or
  // notification client is available for this delegated turn.
  const parentThread = crypto.randomUUID();
  const caller = {
    ...row("c".repeat(32), "codex"),
    reference: { source: "kite:codex", agent: "codex", kind: "id", value: parentThread },
  };
  const delegation = {
    parent: { machine: "caller-machine", sessionId: caller.id, provider: caller.provider },
    policy: "strict",
    label: "existing child",
  };
  const existing = Array.from({ length: 15 }, (_, index) => ({
    ...row(index.toString(16).padStart(32, "0")),
    cwd,
    delegation,
  }));
  writeFileSync(
    catalogFile,
    JSON.stringify({ version: 1, revision: 1, sessions: [...existing, foreign, caller] }),
    { mode: 0o600 },
  );
  const health = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
  });
  const trace = join(home, "native.jsonl");
  const extra = {
    DEEPSEEK_API_KEY: "owned-fixture",
    KITE_ENABLE_PLY: "1",
    KITE_PLY_MODEL: "fixture-model",
    KITE_PLY_PROVIDER: "fixture",
    KITE_PLY_HEALTH_URL: `http://127.0.0.1:${health.port}/models`,
    KITE_PLY_COMMAND: JSON.stringify([process.execPath, fixture, "ply", "--record", trace]),
  };
  const tokenFile = join(home, "test-token"),
    peers = join(home, "test-peers.json");
  const server = Bun.spawn(
    [
      process.execPath,
      cli,
      "acp",
      "serve",
      "--workspace",
      cwd,
      "--port",
      "0",
      "--provider",
      "ply",
      "--token-file",
      tokenFile,
      "--terminal-path",
      join(home, "no-herdr"),
    ],
    {
      env: env(home, extra),
      stdin: "ignore",
      stdout: "pipe",
      stderr: "ignore",
    },
  );
  const output = lines(server.stdout, 4096)[Symbol.asyncIterator]();
  let ownerPid: number | undefined, ownerTicks: string | undefined;
  let legacy: AcpRpc | undefined;
  try {
    const endpoint = object(parse(string((await output.next()).value)));
    const peer = { url: string(endpoint.url), tokenFile };
    writeFileSync(peers, JSON.stringify({ peers: { isolated: peer } }), { mode: 0o600 });
    const control = (action: string, args: string[] = [], prompt?: string) =>
      command(
        home,
        ["acp", action, "--peers", peers, "--peer", "isolated", ...args],
        prompt,
        extra,
      );
    const result = async (action: string, args: string[] = [], prompt?: string) => {
      const value = await control(action, args, prompt);
      expect(value.code, value.stderr.toString()).toBe(0);
      return object(parse(value.stdout.toString()));
    };

    legacy = new AcpRpc();
    await legacy.connect(peer);
    const hello = object(await legacy.call("initialize", { protocolVersion: 1 }));
    expect(object(object(hello._meta).kite).controlPlaneVersion).toBe(2);
    expect(array(object(await legacy.call("session/list", {})).sessions)).toHaveLength(15);
    legacy.close();
    const model = JSON.stringify(["fixture", "fixture-model"]);
    const create = [
      "--cwd",
      cwd,
      "--provider",
      "ply",
      "--parent-machine",
      "caller-machine",
      "--parent-session",
      caller.id,
      "--label",
      "approval fixture",
      "--model",
      model,
      "--effort",
      "off",
      "--policy",
      "human_in_the_loop",
      "--write-lock",
    ];
    const spawned = await result("spawn", create),
      id = string(spawned.sessionId);
    const thread = string(object(object(spawned._meta).kite).threadId);
    const statePath = join(home, "harnesses", thread, "state.json");
    ({ pid: ownerPid, start_ticks: ownerTicks } = JSON.parse(readFileSync(statePath, "utf8")));
    const overflow = await control("spawn", create);
    expect(overflow.code).toBe(1);
    expect(overflow.stderr.toString()).toContain("quota");
    expect(array((await result("list", ["--parent-session", caller.id])).sessions)).toHaveLength(
      16,
    );
    const catalog = object(parse((await command(home, ["catalog-read"])).stdout.toString()));
    const rewrite = array(catalog.sessions).map((value) => {
      const { delegation: _delegation, acp_selection: _selection, ...copy } = object(value);
      return copy;
    });
    const saved = await command(
      home,
      ["catalog-write"],
      JSON.stringify({ revision: catalog.revision, sessions: rewrite }),
    );
    expect(saved.code).toBe(0);
    const diskRows = array(object(parse(readFileSync(catalogFile, "utf8"))).sessions).map(object);
    expect(diskRows.find((r) => r.id === foreign.id)).toEqual(foreign);
    expect(diskRows.find((r) => r.id === id)?.delegation).toMatchObject({
      label: "approval fixture",
    });

    const session = ["--session", id];
    const invalid = await control("send", [...session, "--effort", "nonexistent"], "must not run");
    expect(invalid.code).toBe(1);
    const sent = await result("send", session, "approve owned fixture");
    expect(sent.state).toBe("working");
    expect(typeof sent.turnId).toBe("string");
    // send has exited and closed its WebSocket. A different connection observes the same turn.
    const wait = await result("wait", [...session, "--timeout-ms", "5000"]);
    expect(wait.timedOut).toBe(false);
    expect(array(wait.sessions)[0]).toMatchObject({
      state: "waiting_approval",
      activeTurnId: sent.turnId,
      model,
      effort: "off",
      pendingInteraction: { kind: "approval", details: { command: "df -h\nfree -h", cwd } },
    });
    expect((await result("release", session)).released).toBe(false);
    const facts = object(
      parse(
        (
          await command(
            home,
            ["notification-facts", "--terminal-path", join(home, "no-herdr")],
            undefined,
            extra,
          )
        ).stdout.toString(),
      ),
    );
    expect(
      array(facts.facts)
        .map(object)
        .some((f) => f.session_id === id),
    ).toBe(false);
    const conflict = await control("spawn", [
      "--cwd",
      cwd,
      "--provider",
      "ply",
      "--write-lock",
      "--standalone",
    ]);
    expect(conflict.code).toBe(1);
    expect(conflict.stderr.toString()).toContain("workspace");

    const approval = object(object(array(wait.sessions)[0]).pendingInteraction);
    const decideArgs = [
      ...session,
      "--approval",
      string(approval.approvalId),
      "--decision",
      "accept",
    ];
    expect((await control("decide", decideArgs)).code).toBe(1);
    const decided = await command(
      home,
      ["acp", "decide", "--peers", peers, "--peer", "isolated", ...decideArgs],
      undefined,
      { ...extra, CODEX_THREAD_ID: parentThread, KITE_ACP_MACHINE: "caller-machine" },
    );
    expect(decided.code, decided.stderr.toString()).toBe(0);
    expect(object(parse(decided.stdout.toString())).decided).toBe(true);
    await waitStatus(join(home, "harnesses", thread), "done");
    const completed = await result("wait", [...session, "--timeout-ms", "5000"]);
    expect(array(completed.sessions)[0]).toMatchObject({
      state: "idle",
      lastTurnId: sent.turnId,
      lastTurnStatus: "completed",
    });
    const read = await result("read", [...session, "--turn", string(sent.turnId)]);
    expect(read.reply).toContain("approve owned fixture");
    expect(array(read.tools)).toContainEqual(
      expect.objectContaining({ command: "df -h\nfree -h", output: "owned result", exitCode: 0 }),
    );
    const nativeStarts = readFileSync(trace, "utf8")
      .trim()
      .split("\n")
      .map((line) => object(parse(line)))
      .filter((event) => event.event === "spawn");
    expect(nativeStarts).toHaveLength(1);
    expect(nativeStarts[0]?.kiteSessionId).toBe(id);

    // Removing the owned gateway projection exercises recovery from the native turn markers.
    rmSync(join(home, ".local/share/kite/acp", `${id}-turns.json`));
    const recovered = await result("read", [...session, "--turn", string(sent.turnId)]);
    expect(recovered.reply).toBe(read.reply);
    expect(array(recovered.tools)[0]).toMatchObject({ exitCode: 0, status: "completed" });
    expect((await result("cancel", session)).state).toBe("idle");
  } finally {
    legacy?.close();
    server.kill();
    await server.exited;
    await output.return?.(undefined);
    if (ownerPid && ownerTicks && live(ownerPid, ownerTicks)) {
      process.kill(ownerPid, "SIGTERM");
      for (let attempt = 0; attempt < 50 && live(ownerPid, ownerTicks); attempt++) await sleep(20);
    }
    health.stop(true);
  }
}, 20_000);

test("Antigravity ask_question projects live async questions, controls, and unwraps form replies", async () => {
  const home = fresh(),
    id = "c".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
        configured,
      )
    ).code,
  ).toBe(0);
  const opened = await command(
    home,
    ["session-open", "--id", id, "--terminal-path", "unused"],
    undefined,
    configured,
  );
  expect(opened.code).toBe(0);
  const ref = object(object(object(parse(opened.stdout.toString())).agent).agent_session);
  const thread = string(ref.value);
  const path = join(home, "harnesses", thread);
  const pid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
  const asyncEvents: Record<string, unknown>[] = [];
  const rpc = new RpcProcess(
    [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
    home,
    (message) => {
      if (message.method === "item/completed") {
        const item = object(object(message.params).item);
        if (item.delivery === "async") asyncEvents.push(item);
      }
    },
    () => {},
    env(home, configured),
  );
  try {
    await rpc.call("initialize", {});
    await rpc.call("turn/start", {
      threadId: thread,
      model: "gemini-pro",
      effort: "high",
      input: [{ type: "text", text: "ask" }],
    });
    await waitStatus(path, "done");
    expect(asyncEvents).toHaveLength(1);
    expect(asyncEvents[0]).toMatchObject({
      type: "agentMessage",
      delivery: "async",
      providerTool: "ask_question",
      questions: [
        { title: "Pick deployment targets", options: ["STG", "PRD"], isMultiSelect: true },
        { title: "Confirm currency", options: ["CNY", "USD"] },
      ],
    });
    const turns = array(
      object(await rpc.call("thread/turns/list", { threadId: thread, limit: 1 })).data,
    );
    expect(turns).toMatchObject([{ status: "completed" }]);
    const callId = string(asyncEvents[0]?.id);
    const facts = await command(
      home,
      ["notification-facts", "--terminal-path", "unused"],
      undefined,
      configured,
    );
    expect(facts.code).toBe(0);
    const fact = array(object(parse(facts.stdout.toString())).facts)
      .map(object)
      .find((entry) => entry.session_id === id);
    expect(string(fact?.controls)).toContain("Run ask_question");

    const envelope = `<send_user_message_question_reply>\n${JSON.stringify([
      {
        questionItemId: JSON.stringify(["ask_question", callId, 0]),
        question: "Pick deployment targets",
        answer: "STG\nPRD",
      },
      {
        questionItemId: JSON.stringify(["ask_question", callId, 1]),
        question: "Confirm currency",
        answer: "CNY",
      },
    ])}\n</send_user_message_question_reply>`;
    await rpc.call("turn/start", {
      threadId: thread,
      input: [{ type: "text", text: envelope }],
    });
    await waitStatus(path, "done");
    const prompts = readFileSync(join(home, "agy-fixture-prompts"), "utf8")
      .trim()
      .split("\n")
      .map((line) => array(parse(line)));
    const lastPromptText = string(object(prompts.at(-1)?.[0]).text);
    expect(lastPromptText).not.toContain("<send_user_message_question_reply>");
    expect(lastPromptText).toContain("1. Pick deployment targets\nSTG\nPRD");
    expect(lastPromptText).toContain("2. Confirm currency\nCNY");
    expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain(
      "<send_user_message_question_reply>",
    );
  } finally {
    rpc.close();
    if (startTicks(pid)) process.kill(pid, "SIGTERM");
  }
}, 15_000);

test("harness-scan keeps ply and dsh passive without spawning ACP processes", async () => {
  const home = fresh();
  const launches = join(home, "managed-probe-launches");
  const trap = join(home, "managed-trap.ts");
  writeFileSync(
    trap,
    `import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(launches)}, "spawned\\n");
process.exit(1);
`,
  );
  const scan = await command(home, ["harness-scan"], undefined, {
    DEEPSEEK_API_KEY: "owned-fixture",
    KITE_ENABLE_PLY: "1",
    KITE_PLY_MODEL: "deepseek-v4-flash",
    KITE_PLY_COMMAND: JSON.stringify([process.execPath, trap, "ply"]),
    KITE_ENABLE_DSH: "1",
    KITE_DSH_MODEL: "deepseek-v4-flash",
    KITE_DSH_COMMAND: JSON.stringify([process.execPath, trap, "dsh"]),
  });
  expect(scan.code, scan.stderr.toString()).toBe(0);
  const ids = array(object(parse(scan.stdout.toString())).providers).map((row) => object(row).id);
  expect(ids).toContain("ply");
  expect(ids).toContain("dsh");
  expect(existsSync(launches)).toBe(false);
});

test("host proxy exits cleanly when the Codex WebSocket server closes while stdin stays open", async () => {
  const home = fresh();
  const stateDir = privateDir(join(home, ".local/state/kite/codex"));
  const socketDir = privateDir(join(home, "sock"));
  const serverScript = join(home, "fake-codex-ws.ts");
  writeFileSync(
    serverScript,
    `import { createHash } from "node:crypto";
import { chmodSync } from "node:fs";
import { createServer } from "node:net";

const mode = process.argv[2];
const socketPath = process.argv[4].replace(/^unix:\\/\\//, "");
const largePayload = JSON.stringify({ ok: true, blob: "z".repeat(256 * 1024) });
const server = createServer((socket) => {
  let header = Buffer.alloc(0);
  const onHandshake = (data: Buffer) => {
    header = Buffer.concat([header, data]);
    if (!header.includes("\\r\\n\\r\\n")) return;
    socket.off("data", onHandshake);
    const key = /Sec-WebSocket-Key: ([^\\r]+)/.exec(header.toString())?.[1] ?? "";
    const accept = createHash("sha1")
      .update(\`\${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11\`)
      .digest("base64");
    socket.write(
      \`HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: \${accept}\\r\\n\\r\\n\`,
    );
    socket.once("data", () => {
      const body = Buffer.from(largePayload);
      const frame = Buffer.alloc(10);
      frame[0] = 0x81;
      frame[1] = 127;
      frame.writeBigUInt64BE(BigInt(body.length), 2);
      socket.write(Buffer.concat([frame, body]));
      if (mode === "clean") socket.write(Buffer.from([0x88, 0x00]));
      else socket.end();
    });
  };
  socket.on("data", onHandshake);
  socket.on("error", () => {});
});
server.listen(socketPath, () => {
  chmodSync(socketPath, 0o600);
  process.stdout.write("ready\\n");
});
setInterval(() => {}, 1000);
`,
  );

  for (const mode of ["clean", "abrupt"] as const) {
    const pane = `hc:proxy-${mode}`;
    const socket = join(socketDir, `${mode}.sock`);
    const owner = Bun.spawn(
      [process.execPath, serverScript, mode, "app-server", `unix://${socket}`],
      { stdin: "ignore", stdout: "pipe", stderr: "pipe" },
    );
    try {
      const readyReader = owner.stdout.getReader();
      expect((await readyReader.read()).done).toBe(false);
      readyReader.releaseLock();
      const ticks = startTicks(owner.pid);
      check(ticks, "fake codex owner process ticks unavailable");
      writeFileSync(
        join(stateDir, `${sha256(pane).slice(0, 20)}.json`),
        JSON.stringify({ protocol: 1, pane, pid: owner.pid, start_ticks: ticks, socket }),
      );
      const child = Bun.spawn([process.execPath, cli, "proxy", "--pane", pane], {
        env: env(home),
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
      });
      try {
        child.stdin.write('{"jsonrpc":"2.0","id":1,"method":"ping"}\n');
        await child.stdin.flush();
        // Keep stdin open and delay stdout consumption to verify non-truncating flush + clean exit.
        await Bun.sleep(50);
        const stdoutPromise = new Response(child.stdout).text();
        const stderrPromise = new Response(child.stderr).text();
        const exit = await Promise.race([child.exited, Bun.sleep(3000).then(() => "still open")]);
        expect(exit).toBe(mode === "clean" ? 0 : 1);
        const stdout = await stdoutPromise;
        expect(stdout).toBe(`${JSON.stringify({ ok: true, blob: "z".repeat(256 * 1024) })}\n`);
        if (mode === "clean") expect(await stderrPromise).toBe("");
        else expect(await stderrPromise).toContain("backend disconnected");
      } finally {
        if (child.exitCode === null) child.kill();
        await child.exited;
      }
    } finally {
      owner.kill("SIGKILL");
      await owner.exited;
    }
  }
}, 15_000);

test("Antigravity recovers from SIGKILL mid-turn with torn history and queued input, preserves native session and fails closed if owner is still alive or native context missing", async () => {
  const home = fresh(),
    id = "e".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_FIXTURE_AGY_SIGNED_IN: "1",
    KITE_FIXTURE_AGY_ENABLE_LOAD: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, "antigravity")] }),
      )
    ).code,
  ).toBe(0);
  const open = (extra: Record<string, string> = {}) =>
    command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, {
      ...configured,
      ...extra,
    });
  const opened = await open();
  expect(opened.code, opened.stderr.toString()).toBe(0);
  const agent = object(object(parse(opened.stdout.toString())).agent);
  const ref = object(agent.agent_session);
  const thread = string(ref.value);
  const path = join(home, "harnesses", thread);
  const currentPid = () =>
    Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
  let pid = currentPid();
  const rpcs: RpcProcess[] = [];
  const connect = (
    extra: Record<string, string> = {},
    onEvent: (msg: import("@kite/protocol").RpcMessage) => void = () => {},
  ) => {
    const client = new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      onEvent,
      () => {},
      env(home, { ...configured, ...extra }),
    );
    rpcs.push(client);
    return client;
  };
  let liveDecoy: Bun.Subprocess | undefined;
  try {
    // 1. Complete Turn 1 so native.json has restorable: true and toolPermission: "default".
    const rpc1 = connect();
    await rpc1.call("initialize", {});
    await rpc1.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      sessionSettings: { mode: "plan", tool_permission: "default" },
      input: [{ type: "text", text: "diff" }],
    });
    await waitStatus(path, "done");
    const savedBefore = object(parse(readFileSync(join(path, "native.json"), "utf8")));
    expect(savedBefore).toMatchObject({
      hasHistory: true,
      restorable: true,
      toolPermission: "default",
    });

    // 2. Start Turn 2 ("approve" -> blocks on approval) + queue Turn 3, then SIGKILL harness-owner (simulating OOM).
    const turn2 = object(
      object(
        await rpc1.call("turn/start", {
          threadId: thread,
          model: "gemini-flash",
          effort: "high",
          sessionSettings: { mode: "plan", tool_permission: "default" },
          input: [{ type: "text", text: "approve" }],
        }),
      ).turn,
    );
    await waitStatus(path, "blocked");
    await rpc1.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      input: [{ type: "text", text: "QUEUED_MUST_NOT_REPLAY" }],
    });
    expect(array(parse(readFileSync(join(path, "queued.json"), "utf8")))).toHaveLength(1);

    rpc1.close();
    process.kill(pid, "SIGKILL");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    // Simulate torn ENOSPC trailing line in history.jsonl while state.json is stuck at "blocked".
    appendFileSync(join(path, "history.jsonl"), '{"id":"torn-oom","type":"response_item"');
    expect(object(parse(readFileSync(join(path, "state.json"), "utf8"))).status).toBe("blocked");

    // 3. notification-facts immediately reports the dead interrupted session (read-only) to unstick notifications.json.
    const deadNotice = await command(
      home,
      ["notification-facts", "--terminal-path", "unused"],
      undefined,
      configured,
    );
    expect(deadNotice.code, deadNotice.stderr.toString()).toBe(0);
    const deadFact = array(object(parse(deadNotice.stdout.toString())).facts)
      .map(object)
      .find((entry) => entry.session_id === id);
    expect(deadFact).toMatchObject({ status: "cancelled", lifecycle: true });
    expect(string(deadFact?.controls)).toContain('"type":"task_aborted"');
    expect(string(deadFact?.controls)).toContain(`"turn_id":"${turn2.id}"`);
    // Still untouched on disk until session-open runs recovery.
    expect(object(parse(readFileSync(join(path, "state.json"), "utf8"))).status).toBe("blocked");

    // 4. Cold-start recovery via session-open (also exercising session/load via OMIT_FROM_LIST=1).
    const recovered = await open({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" });
    expect(recovered.code, recovered.stderr.toString()).toBe(0);
    const recoveredAgent = object(object(parse(recovered.stdout.toString())).agent);
    expect(recoveredAgent.agent_session).toEqual(ref);
    expect(recoveredAgent.agent_status).toBe("idle");
    pid = currentPid();

    // native.json preserved; queued.json cleared and never replayed.
    expect(object(parse(readFileSync(join(path, "native.json"), "utf8")))).toMatchObject({
      sessionId: savedBefore.sessionId,
      toolPermission: "default",
    });
    expect(parse(readFileSync(join(path, "queued.json"), "utf8"))).toEqual([]);
    expect(readFileSync(join(home, "agy-fixture-prompts"), "utf8")).not.toContain(
      "QUEUED_MUST_NOT_REPLAY",
    );

    // Unified history projects inline task_aborted error mentioning approval & queued message.
    const histRes = await command(
      home,
      ["history", "--provider", "antigravity", "--thread", thread],
      undefined,
      configured,
    );
    expect(histRes.code, histRes.stderr.toString()).toBe(0);
    const headerEnd = histRes.stdout.indexOf(10, histRes.stdout.indexOf(10) + 1);
    const transcript = gunzipSync(histRes.stdout.subarray(headerEnd + 1)).toString();
    expect(transcript).toContain('"type":"task_aborted"');
    expect(transcript).toContain("while awaiting approval");
    expect(transcript).toContain("1 queued message(s) were not sent");

    // thread/resume delivers deduplicatable "error" notification with turnId and returns resumable "idle".
    const events: import("@kite/protocol").RpcMessage[] = [];
    const rpc2 = connect({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" }, (msg) => events.push(msg));
    await rpc2.call("initialize", {});
    const resumed = object(await rpc2.call("thread/resume", { threadId: thread }));
    expect(object(resumed.thread).status).toEqual({ type: "idle" });
    for (let i = 0; i < 50 && !events.some((e) => e.method === "error"); i++) await sleep(10);
    const errEvent = events.find((e) => e.method === "error");
    expect(errEvent).toBeDefined();
    expect(object(errEvent?.params)).toMatchObject({
      willRetry: false,
      turnId: turn2.id,
    });
    const turns = array(
      object(await rpc2.call("thread/turns/list", { threadId: thread, limit: 1 })).data,
    ).map(object);
    expect(turns[0]).toMatchObject({ id: turn2.id, status: "interrupted" });
    expect(string(object(turns[0]?.error).message)).toContain("while awaiting approval");

    // 5. Next turn resumes seamlessly in the SAME native Antigravity session (recovered via session/load),
    // receives one-shot trailing <kite-recovery-context> without polluting history.jsonl, and drops it on turn 2.
    expect(
      object(parse(readFileSync(join(path, "state.json"), "utf8"))).recovery_context,
    ).toMatchObject({
      cause: "interrupted",
      was_blocked: true,
      discarded_queued: 1,
    });
    await rpc2.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      input: [{ type: "text", text: "continue" }],
    });
    await waitStatus(path, "done");
    const promptsAfterFirst = readFileSync(join(home, "agy-fixture-prompts"), "utf8")
      .trim()
      .split("\n")
      .map((line) => array(parse(line)).map(object));
    const firstRecoveredPrompt = promptsAfterFirst.at(-1);
    expect(firstRecoveredPrompt).toHaveLength(2);
    expect(firstRecoveredPrompt?.[0]).toEqual({ type: "text", text: "continue" });
    expect(string(firstRecoveredPrompt?.[1]?.text)).toContain("<kite-recovery-context>");
    expect(string(firstRecoveredPrompt?.[1]?.text)).toContain("pending a user permission decision");
    expect(string(firstRecoveredPrompt?.[1]?.text)).toContain("1 queued follow-up message(s)");
    expect(
      object(parse(readFileSync(join(path, "state.json"), "utf8"))).recovery_context,
    ).toBeUndefined();
    const historyAfter = readFileSync(join(path, "history.jsonl"), "utf8");
    expect(historyAfter).toContain("Restored true gemini-flash high default");
    expect(historyAfter).not.toContain("<kite-recovery-context>");
    const methodsAfterLoad = readFileSync(join(home, "agy-fixture-methods"), "utf8");
    expect(methodsAfterLoad.match(/^session\/new$/gm)).toHaveLength(1);
    expect(methodsAfterLoad).toContain("session/load");
    const resumesBefore = methodsAfterLoad.match(/^session\/resume$/gm)?.length ?? 0;

    // Subsequent clean turn MUST NOT re-inject <kite-recovery-context>.
    await rpc2.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      input: [{ type: "text", text: "diff" }],
    });
    await waitStatus(path, "done");
    const promptsAfterSecond = readFileSync(join(home, "agy-fixture-prompts"), "utf8")
      .trim()
      .split("\n")
      .map((line) => array(parse(line)).map(object));
    expect(promptsAfterSecond.at(-1)).toEqual([{ type: "text", text: "diff" }]);

    // 5b. Exercise standard session/resume recovery (session still in session/list, without OMIT_FROM_LIST).
    const turn4 = object(
      object(
        await rpc2.call("turn/start", {
          threadId: thread,
          model: "gemini-flash",
          effort: "high",
          input: [{ type: "text", text: "approve" }],
        }),
      ).turn,
    );
    await waitStatus(path, "blocked");
    rpc2.close();
    process.kill(pid, "SIGKILL");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    const recoveredResume = await open();
    expect(recoveredResume.code, recoveredResume.stderr.toString()).toBe(0);
    expect(object(object(parse(recoveredResume.stdout.toString())).agent).agent_status).toBe(
      "idle",
    );
    pid = currentPid();
    const rpc3 = connect();
    await rpc3.call("initialize", {});
    const turnsAfterResume = array(
      object(await rpc3.call("thread/turns/list", { threadId: thread, limit: 1 })).data,
    ).map(object);
    expect(turnsAfterResume[0]).toMatchObject({ id: turn4.id, status: "interrupted" });
    await rpc3.call("turn/start", {
      threadId: thread,
      model: "gemini-flash",
      effort: "high",
      input: [{ type: "text", text: "continue" }],
    });
    await waitStatus(path, "done");
    const methodsAfterResume = readFileSync(join(home, "agy-fixture-methods"), "utf8");
    expect(methodsAfterResume.match(/^session\/new$/gm)).toHaveLength(1);
    expect(methodsAfterResume.match(/^session\/resume$/gm)?.length ?? 0).toBe(resumesBefore + 1);
    rpc3.close();

    // 6. Fail-closed guard: if recorded PID is still alive without owner.sock, session-open MUST fail.
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    liveDecoy = Bun.spawn([process.execPath, "-e", "setInterval(() => {}, 1000);"], {
      stdin: "ignore",
      stdout: "ignore",
      stderr: "ignore",
    });
    const decoyTicks = startTicks(liveDecoy.pid);
    check(decoyTicks, "decoy process ticks unavailable");
    writeFileSync(
      join(path, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "working",
        revision: 99,
        pid: liveDecoy.pid,
        start_ticks: decoyTicks,
        turn_id: "turn-alive-guard",
      }),
    );
    const blockedByLive = await open();
    expect(blockedByLive.code).toBe(1);
    expect(blockedByLive.stderr.toString()).toContain("existing harness owner is unavailable");
    liveDecoy.kill("SIGKILL");
    await liveDecoy.exited;
    liveDecoy = undefined;

    // 7. Fail-closed guard: genuinely missing Antigravity native context still fails cold-start after recovery.
    rmSync(join(home, "agy-fixture-session"));
    const missingNative = await open({ KITE_FIXTURE_AGY_OMIT_FROM_LIST: "1" });
    expect(missingNative.code).not.toBe(0);
  } finally {
    for (const rpc of rpcs) rpc.close();
    if (liveDecoy && liveDecoy.exitCode === null) {
      liveDecoy.kill("SIGKILL");
      await liveDecoy.exited;
    }
    if (startTicks(pid)) process.kill(pid, "SIGKILL");
  }
}, 20_000);

for (const provider of ["ply", "dsh"] as const) {
  test(`${provider} recovers cleanly from SIGKILL mid-turn with torn history and queued input`, async () => {
    const home = fresh(),
      id = (provider === "ply" ? "1" : "2").repeat(32),
      health = Bun.serve({
        port: 0,
        hostname: "127.0.0.1",
        fetch: () => Response.json({ data: [{ id: "fixture-model" }] }),
      });
    const upper = provider.toUpperCase(),
      extra: NodeJS.ProcessEnv = {
        DEEPSEEK_API_KEY: "owned-fixture",
        [`KITE_ENABLE_${upper}`]: "1",
        [`KITE_${upper}_COMMAND`]: JSON.stringify([process.execPath, fixture, provider]),
        [`KITE_${upper}_MODEL`]: "fixture-model",
        [`KITE_${upper}_PROVIDER`]: "fixture",
        [`KITE_${upper}_HEALTH_URL`]: `http://127.0.0.1:${health.port}/models`,
      };
    let ownerPid: number | undefined;
    const rpcs: RpcProcess[] = [];
    try {
      expect(
        (
          await command(
            home,
            ["catalog-write"],
            JSON.stringify({ version: 1, revision: 0, sessions: [row(id, provider)] }),
          )
        ).code,
      ).toBe(0);
      const open = () =>
        command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, extra);
      const opened = await open();
      expect(opened.code, opened.stderr.toString()).toBe(0);
      const agent = object(object(parse(opened.stdout.toString())).agent);
      const thread = string(object(agent.agent_session).value);
      const path = join(home, "harnesses", thread);
      ownerPid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);

      const rpc1 = new RpcProcess(
        [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
        home,
        () => {},
        () => {},
        env(home, extra),
      );
      rpcs.push(rpc1);
      await rpc1.call("initialize", {});
      const model = string(object(array(object(await rpc1.call("model/list", {})).data)[0]).model);
      const blockedTurn = object(
        object(
          await rpc1.call("turn/start", {
            threadId: thread,
            model,
            effort: "high",
            input: [{ type: "text", text: "wait then approve" }],
          }),
        ).turn,
      );
      await waitStatus(path, "blocked");
      await rpc1.call("turn/start", {
        threadId: thread,
        model,
        effort: "high",
        input: [{ type: "text", text: "QUEUED_PRE_CRASH_NEVER_REPLAY" }],
      });
      rpc1.close();

      // SIGKILL owner mid-turn and corrupt tail of history.jsonl.
      process.kill(ownerPid, "SIGKILL");
      for (let i = 0; i < 100 && startTicks(ownerPid); i++) await sleep(20);
      appendFileSync(join(path, "history.jsonl"), '{"id":"torn-line"');

      // Reopen recovers without bricking, clears queued.json, preserves native.json, and continues same session.
      const reopened = await open();
      expect(reopened.code, reopened.stderr.toString()).toBe(0);
      const reopenedAgent = object(object(parse(reopened.stdout.toString())).agent);
      expect(reopenedAgent.pane_id).toBe(agent.pane_id);
      expect(reopenedAgent.agent_status).toBe("idle");
      ownerPid = Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
      expect(parse(readFileSync(join(path, "queued.json"), "utf8"))).toEqual([]);

      const rpc2 = new RpcProcess(
        [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
        home,
        () => {},
        () => {},
        env(home, extra),
      );
      rpcs.push(rpc2);
      await rpc2.call("initialize", {});
      const turns = array(
        object(await rpc2.call("thread/turns/list", { threadId: thread, limit: 1 })).data,
      ).map(object);
      expect(turns[0]).toMatchObject({ id: blockedTurn.id, status: "interrupted" });

      await rpc2.call("turn/start", {
        threadId: thread,
        model,
        effort: "high",
        input: [{ type: "text", text: "post-recovery prompt" }],
      });
      await waitStatus(path, "done");
      const firstRows = readFileSync(join(path, "history.jsonl"), "utf8")
        .trim()
        .split("\n")
        .map((line) => object(parse(line)));
      // User history row is clean (never polluted with <kite-recovery-context>),
      // while native fixture echo proves Ply/DSH received the trailing one-shot recovery block on turn 1.
      const userRows = firstRows.filter(
        (entry) =>
          entry.type === "response_item" &&
          object(entry.payload).type === "message" &&
          object(entry.payload).role === "user",
      );
      expect(JSON.stringify(userRows)).toContain("post-recovery prompt");
      expect(JSON.stringify(userRows)).not.toContain("<kite-recovery-context>");
      const assistantAfterFirst = firstRows.findLast(
        (entry) =>
          entry.type === "response_item" &&
          object(entry.payload).type === "message" &&
          object(entry.payload).role === "assistant",
      );
      expect(JSON.stringify(assistantAfterFirst)).toContain("<kite-recovery-context>");
      expect(
        object(parse(readFileSync(join(path, "state.json"), "utf8"))).recovery_context,
      ).toBeUndefined();

      // Turn 2 after recovery MUST NOT re-inject <kite-recovery-context>.
      await rpc2.call("turn/start", {
        threadId: thread,
        model,
        effort: "high",
        input: [{ type: "text", text: "second clean prompt" }],
      });
      await waitStatus(path, "done");
      const secondRows = readFileSync(join(path, "history.jsonl"), "utf8")
        .trim()
        .split("\n")
        .map((line) => object(parse(line)));
      const assistantAfterSecond = secondRows.findLast(
        (entry) =>
          entry.type === "response_item" &&
          object(entry.payload).type === "message" &&
          object(entry.payload).role === "assistant",
      );
      expect(JSON.stringify(assistantAfterSecond)).toContain("second clean prompt");
      expect(JSON.stringify(assistantAfterSecond)).not.toContain("<kite-recovery-context>");

      const history = readFileSync(join(path, "history.jsonl"), "utf8");
      expect(history).toContain("post-recovery prompt");
      expect(history).toContain('"type":"task_aborted"');
      expect(history).not.toContain("native-2:QUEUED_PRE_CRASH_NEVER_REPLAY");
      expect(history).not.toContain('"id":"torn-line"');
    } finally {
      for (const rpc of rpcs) rpc.close();
      if (ownerPid && startTicks(ownerPid)) process.kill(ownerPid, "SIGKILL");
      health.stop(true);
    }
  }, 15_000);
}

test("Pi host lifecycle: scan, open, models/skills/approval/cancel, cold-start resume, and delete", async () => {
  const home = fresh(),
    id = "c".repeat(32),
    provider = "pi";
  const configured = {
    KITE_ENABLE_PI: "1",
    KITE_PI_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/pi.ts"),
      "--mode",
      "rpc",
    ]),
  };
  const scan = async (extra: NodeJS.ProcessEnv) => {
    const result = await command(home, ["harness-scan"], undefined, extra);
    expect(result.code, result.stderr.toString()).toBe(0);
    return array(object(parse(result.stdout.toString())).providers).map(object);
  };
  expect((await scan({ ...configured, KITE_ENABLE_PI: "0" })).some((r) => r.id === provider)).toBe(
    false,
  );
  expect(
    (
      await scan({
        ...configured,
        KITE_PI_COMMAND: JSON.stringify([join(home, "missing-pi"), "--mode", "rpc"]),
      })
    ).some((r) => r.id === provider),
  ).toBe(false);
  expect((await scan(configured)).find((r) => r.id === provider)).toMatchObject({
    id: "pi",
    managed_chat: true,
    models: true,
    attachments: true,
    skills: true,
    usage: false,
    pause: false,
    terminal: false,
    release: true,
  });
  // Passive harness-scan never cold-spawns Pi.
  expect(existsSync(join(home, "pi-fixture-launches.jsonl"))).toBe(false);

  expect(
    (
      await command(
        home,
        ["catalog-write"],
        JSON.stringify({ revision: 0, sessions: [row(id, provider)] }),
      )
    ).code,
  ).toBe(0);
  const open = (extra: NodeJS.ProcessEnv = configured) =>
    command(home, ["session-open", "--id", id, "--terminal-path", "unused"], undefined, extra);
  expect((await open({ ...configured, KITE_FIXTURE_PI_EMPTY_MODELS: "1" })).code).not.toBe(0);

  const reference = (value: Awaited<ReturnType<typeof open>>) => {
    expect(value.code, value.stderr.toString()).toBe(0);
    return object(object(object(parse(value.stdout.toString())).agent).agent_session);
  };
  const [first, second] = await Promise.all([open(), open()]);
  const ref = reference(first);
  expect(reference(second)).toEqual(ref);
  expect(ref).toMatchObject({ agent: "pi", source: "kite:harness", kind: "id" });

  const thread = string(ref.value),
    path = join(home, "harnesses", thread);
  const currentPid = () =>
    Number(object(parse(readFileSync(join(path, "state.json"), "utf8"))).pid);
  let pid = currentPid();
  let permission: import("@kite/protocol").RpcMessage | undefined;
  const client = () =>
    new RpcProcess(
      [process.execPath, cli, "proxy", "--pane", `kite-harness-${thread}`],
      home,
      () => {},
      (message) => {
        permission = message;
      },
      env(home, configured),
    );
  let rpc = client();
  try {
    await rpc.call("initialize", {});
    const models = array(object(await rpc.call("model/list", {})).data).map(object);
    expect(models.find((m) => m.model === "google-ai-ultra/gemini-4-neon")).toMatchObject({
      displayName: "Gemini 4 Neon (google-ai-ultra)",
      inputModalities: ["text", "image"],
      isDefault: true,
    });
    const config = object(object(await rpc.call("config/read", {})).config);
    expect(config.session_settings).toMatchObject([
      { id: "tool_permission", currentValue: "turbo" },
    ]);
    const skills = object(await rpc.call("skills/list", { cwds: [home], forceReload: true }));
    expect(array(object(array(skills.data)[0]).skills).map((entry) => object(entry).name)).toEqual([
      "skill:kite",
      "fix-tests",
      "mcp",
    ]);

    // Switch to default tool_permission -> approve prompt blocks on confirmation -> decline
    await rpc.call("turn/start", {
      threadId: thread,
      model: "openai/gpt-6.3-astra",
      effort: "xhigh",
      sessionSettings: { tool_permission: "default" },
      input: [{ type: "text", text: "approve" }],
    });
    await waitStatus(path, "blocked");
    for (let i = 0; !permission && i < 100; i++) await sleep(20);
    check(permission, "Pi permission not delivered");
    expect(object(permission.params).command).toBe("printf kite-pi-fixture");
    rpc.write({ id: string(permission.id), result: { decision: "decline" } });
    await waitStatus(path, "done");

    const saved = object(parse(readFileSync(join(path, "native.json"), "utf8")));
    expect(saved).toMatchObject({ hasHistory: true, restorable: true, toolPermission: "default" });
    expect(existsSync(string(saved.sessionFile))).toBe(true);

    const lifecycle = await command(
      home,
      ["lifecycle-facts", "--terminal-path", "unused"],
      undefined,
      configured,
    );
    expect(lifecycle.code).toBe(0);
    expect(array(object(parse(lifecycle.stdout.toString())).facts)).toMatchObject([
      { session_id: id, idle: true, persisted: true },
    ]);

    const history = await command(
      home,
      ["history", "--provider", "pi", "--thread", thread],
      undefined,
      configured,
    );
    expect(history.code).toBe(0);
    const headerEnd = history.stdout.indexOf(10, history.stdout.indexOf(10) + 1);
    const transcript = gunzipSync(history.stdout.subarray(headerEnd + 1)).toString();
    expect(transcript).toMatch(
      /Checking[\s\S]*"type":"function_call"[\s\S]*Tool execution declined by user[\s\S]*Continued/,
    );
    expect(transcript).toContain('"exitCode":1');
    expect(transcript).not.toContain("PRIVATE_PI_THOUGHT");

    // Cold-start owner restart resumes the exact Pi sessionFile and preserves toolPermission
    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    expect(reference(await open())).toEqual(ref);
    pid = currentPid();
    rpc = client();
    await rpc.call("initialize", {});
    await rpc.call("turn/start", {
      threadId: thread,
      model: "openai/gpt-6.3-astra",
      effort: "xhigh",
      input: [
        { type: "text", text: "$skill:kite\n\ncontinue" },
        { type: "skill", name: "skill:kite", path: "/skills/kite/SKILL.md" },
      ],
    });
    await waitStatus(path, "done");
    expect(readFileSync(join(path, "history.jsonl"), "utf8")).toContain(
      "Restored true openai/gpt-6.3-astra xhigh images=0 msg=/skill:kite",
    );

    // Cleanly stop owner and delete Pi session from catalog
    rpc.close();
    process.kill(pid, "SIGTERM");
    for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    const deleted = await command(home, [
      "session-delete",
      "--id",
      id,
      "--terminal-path",
      "unused",
    ]);
    expect(deleted.code, deleted.stderr.toString()).toBe(0);
    expect(object(parse(deleted.stdout.toString())).sessions).toEqual([]);
  } finally {
    rpc.close();
    if (startTicks(pid)) process.kill(pid, "SIGTERM");
  }
}, 15_000);

test("session-create-open CLI atomically creates draft, opens session, and retains draft on open failure", async () => {
  const home = fresh();
  const id = "d".repeat(32);
  const failedId = "e".repeat(32);
  const configured = {
    KITE_ENABLE_ANTIGRAVITY: "1",
    KITE_ANTIGRAVITY_COMMAND: JSON.stringify([
      process.execPath,
      resolve("packages/host/test/fixtures/antigravity.ts"),
    ]),
  };
  let pid = 0;
  try {
    const opened = await command(
      home,
      ["session-create-open", "--terminal-path", "none"],
      JSON.stringify({ id, provider: "antigravity", title: "", cwd: home }),
      { ...configured, KITE_FIXTURE_AGY_SIGNED_IN: "1" },
    );
    expect(opened.code, opened.stderr.toString()).toBe(0);
    const body = object(parse(opened.stdout.toString()));
    const ref = object(object(body.agent).agent_session);
    expect(ref).toMatchObject({ agent: "antigravity", source: "kite:harness", kind: "id" });
    expect(body.record).toMatchObject({
      id,
      provider: "antigravity",
      automatic_title: true,
      archived: false,
      cwd: home,
    });
    expect(typeof body.revision).toBe("number");
    const thread = string(ref.value);
    pid = Number(
      object(parse(readFileSync(join(home, "harnesses", thread, "state.json"), "utf8"))).pid,
    );

    const failed = await command(
      home,
      ["session-create-open"],
      JSON.stringify({ id: failedId, provider: "antigravity", title: "Retained Draft", cwd: home }),
      { ...configured, KITE_FIXTURE_AGY_SIGNED_IN: "0" },
    );
    expect(failed.code).not.toBe(0);
    const catalog = await command(home, ["catalog-read"]);
    expect(catalog.code, catalog.stderr.toString()).toBe(0);
    const rows = array(object(parse(catalog.stdout.toString())).sessions).map(object);
    expect(rows.find((entry) => entry.id === failedId)).toMatchObject({
      id: failedId,
      provider: "antigravity",
      title: "Retained Draft",
      automatic_title: false,
      archived: false,
    });
  } finally {
    if (pid && startTicks(pid)) {
      process.kill(pid, "SIGTERM");
      for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(20);
    }
  }
}, 15_000);

test("catalog-note CLI enforces explicit boolean activity flag and preserves updated_ms on preview-only refreshes", async () => {
  const home = fresh();
  const id = "f".repeat(32);
  const initialUpdatedMs = 1_790_000_000_000;
  const seed = await command(
    home,
    ["catalog-write"],
    JSON.stringify({
      revision: 0,
      sessions: [
        {
          ...row(id, "antigravity"),
          preview: "initial prompt",
          created_ms: initialUpdatedMs,
          updated_ms: initialUpdatedMs,
        },
      ],
    }),
  );
  expect(seed.code, seed.stderr.toString()).toBe(0);

  // Missing explicit boolean activity flag must fail closed under BACKEND_PROTOCOL = 11.
  const missingFlag = await command(
    home,
    ["catalog-note", "--id", id],
    JSON.stringify({ preview: "legacy caller payload", title: null }),
  );
  expect(missingFlag.code).not.toBe(0);

  // Preview-only history sync (activity: false) updates preview without touching updated_ms.
  const previewOnly = await command(
    home,
    ["catalog-note", "--id", id],
    JSON.stringify({ preview: "delayed history reply", title: null, activity: false }),
  );
  expect(previewOnly.code, previewOnly.stderr.toString()).toBe(0);
  const previewReceipt = object(parse(previewOnly.stdout.toString()));
  expect(object(previewReceipt.record).preview).toBe("delayed history reply");
  expect(object(previewReceipt.record).updated_ms).toBe(initialUpdatedMs);

  // Genuine new turn activity (activity: true) advances updated_ms even when preview text repeats.
  const activeTurn = await command(
    home,
    ["catalog-note", "--id", id],
    JSON.stringify({ preview: "delayed history reply", title: null, activity: true }),
  );
  expect(activeTurn.code, activeTurn.stderr.toString()).toBe(0);
  const activeReceipt = object(parse(activeTurn.stdout.toString()));
  expect(Number(object(activeReceipt.record).updated_ms)).toBeGreaterThan(initialUpdatedMs);
});
