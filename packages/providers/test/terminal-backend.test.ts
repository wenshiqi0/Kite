import { afterAll, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { catalogRead, catalogWrite, markSessionDeleted, sessionDeleted } from "../src/catalog";
import {
  detectTerminalBackend,
  isValidOwnerHandle,
  normalizeRuntimeAttachment,
  probeHerdrCoreVersion,
  rawTerminalRequest,
} from "../src/terminal-backend";

const root = mkdtempSync(join(tmpdir(), "kite-terminal-backend-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));

function makeHcFixture(): { binary: string; logFile: string } {
  const dir = mkdtempSync(join(root, "hc-"));
  const binary = join(dir, "hc");
  const logFile = join(dir, "calls.jsonl");
  writeFileSync(
    binary,
    `#!${process.execPath}
import { appendFileSync } from "node:fs";
const args = process.argv.slice(2);
appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(args) + "\\n");
if (args[0] === "--version") {
  console.log("herdr-core 0.1.0");
  process.exit(0);
}
if (args[0] === "list" && args[1] === "--json") {
  console.log(JSON.stringify({
    terminals: [
      {
        id: "t1",
        name: "codex-work",
        cwd: "/ws/demo",
        agent: "codex",
        status: "running",
        agent_session_id: "11111111-2222-3333-4444-555555555555",
        revision: 7
      }
    ]
  }));
  process.exit(0);
}
if (args[0] === "read" && args[2] === "--json") {
  if (args[1] === "missing") {
    console.error("terminal not_found");
    process.exit(1);
  }
  console.log(JSON.stringify({
    id: args[1],
    shell_pid: 4242,
    foreground_process_group_id: 4242,
    foreground_processes: [],
    cwd: "/ws/demo"
  }));
  process.exit(0);
}
if (args[0] === "create" && args[1] === "--json") {
  console.log(JSON.stringify({ id: "t2", workspace_id: "hc" }));
  process.exit(0);
}
if (args[0] === "send" || args[0] === "keys") {
  process.exit(0);
}
console.error("unknown hc args");
process.exit(1);
`,
  );
  chmodSync(binary, 0o700);
  return { binary, logFile };
}

test("detects backend kind and validates owner handles + runtime attachments", () => {
  expect(detectTerminalBackend("none")).toBe("none");
  expect(detectTerminalBackend("")).toBe("none");
  expect(detectTerminalBackend(undefined)).toBe("none");
  expect(detectTerminalBackend("/usr/local/bin/hc")).toBe("herdr_core");
  expect(detectTerminalBackend("/usr/local/bin/herdr")).toBe("herdr_tui");

  expect(isValidOwnerHandle("w1:p1")).toBe(true);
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
});

test("Herdr-free none mode degrades gracefully without spawning a binary", async () => {
  expect(await rawTerminalRequest("none", { id: "r1", method: "agent.list", params: {} })).toEqual({
    id: "r1",
    result: { agents: [] },
  });
  const missing = await rawTerminalRequest("", {
    id: "r2",
    method: "pane.process_info",
    params: { pane_id: "w1:p1" },
  });
  expect((missing.error as Record<string, unknown>).code).toBe("not_found");
});

test("herdr-core hc adapter lists, reads, creates, and starts agents cleanly", async () => {
  const { binary, logFile } = makeHcFixture();
  expect(await probeHerdrCoreVersion(binary)).toBe("herdr-core 0.1.0");

  const list = await rawTerminalRequest(binary, { id: "1", method: "agent.list", params: {} });
  const agents = (list.result as Record<string, unknown>).agents as Record<string, unknown>[];
  expect(agents).toHaveLength(1);
  expect(agents[0]).toMatchObject({
    terminal_id: "hc:t1",
    pane_id: "hc:t1",
    agent: "codex",
    agent_status: "working",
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

  const proc = await rawTerminalRequest(binary, {
    id: "2",
    method: "pane.process_info",
    params: { pane_id: "hc:t1" },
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
    params: { cwd: "/ws/demo", label: "kite-codex" },
  });
  expect((created.result as Record<string, unknown>).root_pane).toEqual({
    pane_id: "hc:t2",
    terminal_id: "hc:t2",
  });

  const started = await rawTerminalRequest(binary, {
    id: "5",
    method: "agent.start",
    params: {
      pane_id: "hc:t2",
      name: "kite-codex-1234",
      kind: "codex",
      args: ["--remote", "unix:///tmp/a.sock"],
    },
  });
  expect((started.result as Record<string, unknown>).agent).toMatchObject({
    pane_id: "hc:t2",
    agent: "codex",
    runtime: { backend: "herdr_core", handle: "t2", workspace_id: "hc" },
  });

  const calls = readFileSync(logFile, "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l) as string[]);
  expect(calls.some((c) => c[0] === "send" && c[1] === "t2")).toBe(true);
  expect(calls.some((c) => c[0] === "keys" && c[1] === "t2" && c[2] === "Enter")).toBe(true);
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
