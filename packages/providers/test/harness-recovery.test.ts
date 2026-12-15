// biome-ignore-all lint/complexity/useLiteralKeys: Verify Owner's private disk-recovery and lifecycle states in isolation.
import { afterEach, beforeEach, expect, test } from "bun:test";
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer, type Server } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  array,
  type NativeAdapter,
  type ObjectValue,
  object,
  parse,
  type SessionRecord,
  string,
} from "@kite/protocol";
import { privateDir, sha256, startTicks } from "@kite/runtime";
import { historyTurn } from "../src/acp-history";
import { inspectOwner, ownerPresent } from "../src/acp-owner";
import { catalogRead, catalogWrite } from "../src/catalog";
import { sessionDelete } from "../src/deletion";
import { harnessDirectory, migrationContext } from "../src/harness";
import {
  inspectHistoryTail,
  readStateFile,
  recoverInterruptedHarness,
} from "../src/harness-recovery";
import { historyProjection, questionRecords } from "../src/history";
import { notificationFacts } from "../src/lifecycle";
import { Dsh } from "../src/native/dsh";
import { Owner } from "../src/owner";

const THREAD = "12345678-1234-4234-8234-123456789abc";
const SESSION_ID = "a".repeat(32);

let root: string;
let harnessDir: string;
let record: SessionRecord;
let prevHome: string | undefined;
let prevHarnessDir: string | undefined;
let servers: Server[] = [];

beforeEach(async () => {
  prevHome = process.env.HOME;
  prevHarnessDir = process.env.KITE_HARNESS_STATE_DIR;
  root = mkdtempSync(join(tmpdir(), "kite-harness-recovery-"));
  process.env.HOME = root;
  process.env.KITE_HARNESS_STATE_DIR = join(root, "harnesses");
  harnessDir = privateDir(harnessDirectory(THREAD));
  record = {
    id: SESSION_ID,
    provider: "antigravity",
    title: "Recovered Swarm Session",
    cwd: root,
    pane_id: `kite-harness-${THREAD}`,
    terminal_id: `kite-harness-${THREAD}`,
    archived: false,
    reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: THREAD },
  };
  await catalogWrite({ version: 1, revision: 0, sessions: [record] });
  writeFileSync(
    join(harnessDir, "session.json"),
    JSON.stringify({
      id: record.id,
      thread: THREAD,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: record.title,
      command: ["agy", "acp"],
      model: "",
    }),
  );
  servers = [];
});

afterEach(() => {
  for (const server of servers) {
    try {
      server.close();
    } catch {
      /* already closed */
    }
  }
  servers = [];
  if (prevHome === undefined) delete process.env.HOME;
  else process.env.HOME = prevHome;
  if (prevHarnessDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
  else process.env.KITE_HARNESS_STATE_DIR = prevHarnessDir;
  rmSync(root, { recursive: true, force: true });
});

async function listenSocket(socketPath: string): Promise<Server> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(socketPath, () => resolve());
  });
  servers.push(server);
  return server;
}

function readHistoryLines(file: string): ObjectValue[] {
  const text = readFileSync(file, "utf8").trim();
  if (!text) return [];
  return text.split("\n").map((line) => object(parse(line)));
}

test("recoverInterruptedHarness repairs torn tail, folds kite_stream, closes unclosed turn, clears queued.json, and preserves native.json", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const nativePath = join(harnessDir, "native.json");
  const queuedPath = join(harnessDir, "queued.json");
  const statePath = join(harnessDir, "state.json");

  const savedNative = {
    sessionId: "99999999-1111-4222-8333-444444444444",
    hasHistory: true,
    restorable: true,
    toolPermission: "turbo",
  };
  writeFileSync(nativePath, JSON.stringify(savedNative));
  writeFileSync(
    queuedPath,
    JSON.stringify([
      [[{ type: "text", text: "secret queued prompt one" }], "gemini-flash", "high", {}],
      [[{ type: "text", text: "secret queued prompt two" }], "gemini-flash", "high", {}],
    ]),
  );
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 11,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-oom-1",
      session_settings: { mode: "plan", tool_permission: "turbo" },
    }),
  );

  // Simulate turn_started + user prompt + two kite_stream checkpoints + torn trailing JSON without newline.
  writeFileSync(
    historyPath,
    `${[
      JSON.stringify({
        id: "turn-oom-1:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-oom-1", failed: false },
      }),
      JSON.stringify({
        id: "turn-oom-1:user",
        type: "response_item",
        payload: { type: "message", role: "user", content: [{ type: "text", text: "Run tests" }] },
      }),
      JSON.stringify({
        id: "epoch:stream-1",
        type: "kite_stream",
        payload: { prefix: [], text: "Running unit tests..." },
      }),
      JSON.stringify({
        id: "epoch:stream-1",
        type: "kite_stream",
        payload: { text: " 42 passed" },
      }),
    ].join("\n")}\n{"id":"torn-enospc","type":"response_item","payl`,
  );

  // Prime questionRecords cache before truncation to ensure cache invalidation runs cleanly.
  expect((await questionRecords(historyPath)).toString()).not.toContain("task_aborted");

  const result = await recoverInterruptedHarness(harnessDir);
  expect(result).toMatchObject({
    recovered: true,
    materializedStream: true,
    closedTurnId: "turn-oom-1",
    discardedQueued: 2,
    status: "cancelled",
  });
  expect(result.truncatedBytes).toBeGreaterThan(0);

  // 1. native.json untouched; queued.json cleared without replaying.
  expect(parse(readFileSync(nativePath, "utf8"))).toEqual(savedNative);
  expect(parse(readFileSync(queuedPath, "utf8"))).toEqual([]);

  // 2. state.json updated atomically preserving revision and settings, without leaking prompt text.
  const recoveredState = object(parse(readFileSync(statePath, "utf8")));
  expect(recoveredState).toMatchObject({
    protocol: 2,
    status: "cancelled",
    revision: 12,
    turn_id: "turn-oom-1",
    last_turn_status: "interrupted",
    interrupted_recovery: true,
    session_settings: { mode: "plan", tool_permission: "turbo" },
  });
  const errorMessage = string(object(recoveredState.last_error).message);
  expect(errorMessage).toContain("2 queued message(s) were not sent");
  expect(errorMessage).not.toContain("secret queued prompt");

  // 3. history.jsonl ends cleanly with materialized stream response_item + task_aborted with error.
  const rows = readHistoryLines(historyPath);
  const materialized = rows.at(-2);
  const aborted = rows.at(-1);
  expect(materialized).toMatchObject({
    id: "epoch:stream-1",
    type: "response_item",
    payload: {
      type: "message",
      role: "assistant",
      content: [{ type: "text", text: "Running unit tests... 42 passed" }],
    },
  });
  expect(typeof object(materialized?.payload)._kite_content_fingerprint).toBe("string");
  expect(aborted).toMatchObject({
    id: "turn-oom-1:task_aborted",
    type: "event_msg",
    payload: {
      type: "task_aborted",
      turn_id: "turn-oom-1",
      failed: true,
      error: { message: errorMessage },
    },
  });

  // 4. All history consumers see partial streamed reply + interruption cleanly.
  expect(historyTurn(record, "turn-oom-1")).toMatchObject({
    turnId: "turn-oom-1",
    reply: "Running unit tests... 42 passed",
    lastTurnStatus: "interrupted",
    stopReason: "cancelled",
  });
  const projected = (await historyProjection(historyPath)).toString();
  expect(projected).toContain("Running unit tests... 42 passed");
  expect(projected).toContain('"type":"task_aborted"');
  expect(projected).toContain("2 queued message(s) were not sent");
  expect(migrationContext(harnessDir)).toContain("Running unit tests... 42 passed");
  expect((await questionRecords(historyPath)).toString()).toContain('"type":"task_aborted"');

  // 5. Idempotency: re-running recovery is a complete no-op.
  const beforeSize = statSync(historyPath).size;
  const second = await recoverInterruptedHarness(harnessDir);
  expect(second).toMatchObject({ recovered: false, truncatedBytes: 0, materializedStream: false });
  expect(statSync(historyPath).size).toBe(beforeSize);
  expect(readHistoryLines(historyPath)).toHaveLength(rows.length);
});

test("recoverInterruptedHarness handles blocked status, newline-terminated corrupt tail, and re-entrant crashes at every step", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const statePath = join(harnessDir, "state.json");
  const queuedPath = join(harnessDir, "queued.json");

  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "blocked",
      revision: 3,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-blocked-1",
    }),
  );
  writeFileSync(
    historyPath,
    `${JSON.stringify({
      id: "turn-blocked-1:task_started",
      type: "event_msg",
      payload: { type: "task_started", turn_id: "turn-blocked-1", failed: false },
    })}\n\0\0corrupt-line-with-newline\n`,
  );

  // Prime questionRecords cache with the corrupt newline-terminated tail present.
  expect((await questionRecords(historyPath)).toString()).toBe("");

  const first = await recoverInterruptedHarness(harnessDir);
  expect(first).toMatchObject({
    recovered: true,
    closedTurnId: "turn-blocked-1",
    status: "cancelled",
  });
  expect(first.truncatedBytes).toBeGreaterThan(0);
  const firstMsg = string(
    object(object(parse(readFileSync(statePath, "utf8"))).last_error).message,
  );
  expect(firstMsg).toContain("while awaiting approval");
  expect((await questionRecords(historyPath)).toString()).toContain('"turn_id":"turn-blocked-1"');

  // Simulate re-entrant crash RIGHT AFTER task_aborted was written, before queued.json and state.json were updated.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "blocked",
      revision: 3,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-blocked-1",
    }),
  );
  writeFileSync(queuedPath, JSON.stringify([[["stale"], "m", "e", {}]]));

  const countBefore = readHistoryLines(historyPath).length;
  const retry = await recoverInterruptedHarness(harnessDir);
  expect(retry).toMatchObject({
    recovered: true,
    discardedQueued: 1,
    status: "cancelled",
  });
  expect(retry.closedTurnId).toBeUndefined();
  // Must NOT duplicate task_aborted in history.jsonl!
  expect(readHistoryLines(historyPath)).toHaveLength(countBefore);
  expect(parse(readFileSync(queuedPath, "utf8"))).toEqual([]);
  const retriedState = object(parse(readFileSync(statePath, "utf8")));
  expect(retriedState).toMatchObject({
    status: "cancelled",
    turn_id: "turn-blocked-1",
    last_turn_status: "interrupted",
    interrupted_recovery: true,
    last_error: { message: firstMsg },
  });
});

test("corrupt or missing state.json repairs accurately without fabricating task_aborted on clean history, and remains inspectable/deletable", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const statePath = join(harnessDir, "state.json");

  // Case 1: corrupt state.json + clean completed history -> repairs to "done", NO spurious task_aborted.
  writeFileSync(statePath, "{corrupt");
  writeFileSync(
    historyPath,
    `${[
      JSON.stringify({
        id: "t-ok:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "t-ok", failed: false },
      }),
      JSON.stringify({
        id: "t-ok:task_complete",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "t-ok", failed: false },
      }),
    ].join("\n")}\n`,
  );

  expect(await ownerPresent(record)).toBe(false);
  expect(await inspectOwner(record)).toEqual({ state: "idle" });

  const repaired = await recoverInterruptedHarness(harnessDir, readStateFile(harnessDir));
  expect(repaired).toMatchObject({ recovered: true, status: "done" });
  expect(repaired.closedTurnId).toBeUndefined();
  expect(readHistoryLines(historyPath)).toHaveLength(2);
  expect(object(parse(readFileSync(statePath, "utf8")))).toMatchObject({
    status: "done",
    turn_id: "t-ok",
    last_turn_status: "completed",
  });
  expect(object(parse(readFileSync(statePath, "utf8"))).interrupted_recovery).toBeUndefined();

  // Case 2: missing state.json + unclosed task_started -> closes with task_aborted.
  rmSync(statePath);
  appendFileSync(
    historyPath,
    `${JSON.stringify({
      id: "t-open:task_started",
      type: "event_msg",
      payload: { type: "task_started", turn_id: "t-open", failed: false },
    })}\n`,
  );
  const fromMissing = await recoverInterruptedHarness(harnessDir, readStateFile(harnessDir));
  expect(fromMissing).toMatchObject({
    recovered: true,
    closedTurnId: "t-open",
    status: "cancelled",
  });
  expect(inspectHistoryTail(historyPath).lastBoundary).toMatchObject({
    type: "task_aborted",
    turnId: "t-open",
    failed: true,
  });

  // Case 3: empty state.json + no history -> repairs to idle without creating history.jsonl.
  rmSync(historyPath);
  writeFileSync(statePath, "");
  const emptyRepair = await recoverInterruptedHarness(harnessDir, readStateFile(harnessDir));
  expect(emptyRepair).toMatchObject({ recovered: true, status: "idle" });
  expect(existsSync(historyPath)).toBe(false);
  expect(object(parse(readFileSync(statePath, "utf8"))).status).toBe("idle");

  // Case 4: dead session with corrupt state.json can still be deleted cleanly.
  writeFileSync(statePath, "{broken");
  const afterDelete = await sessionDelete(record.id, "none");
  expect(afterDelete.sessions).toEqual([]);
  expect((await catalogRead()).sessions).toEqual([]);
});

test("Owner cold start preserves interruption signal, monotonic revision, session_settings, thread/resume error dedupe, and inspectOwner", async () => {
  const statePath = join(harnessDir, "state.json");
  const errorMsg =
    "The previous harness turn was interrupted unexpectedly; inspect history before continuing";
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "cancelled",
      revision: 9,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-crash-9",
      last_turn_status: "interrupted",
      interrupted_recovery: true,
      last_error: { message: errorMsg },
      session_settings: { mode: "plan", tool_permission: "turbo" },
    }),
  );

  const owner = new Owner(harnessDir);
  const notifications: Array<{ method: string; params: ObjectValue }> = [];
  owner["notify"] = (method, params) => {
    notifications.push({ method, params });
  };
  const mockAdapter: NativeAdapter = {
    models: [
      {
        model: "gemini-flash",
        displayName: "Flash",
        description: "",
        hidden: false,
        isDefault: true,
        inputModalities: ["text"],
        supportedReasoningEfforts: [{ reasoningEffort: "high", description: "High" }],
        defaultReasoningEffort: "high",
      },
    ],
    currentModel: "gemini-flash",
    currentEffort: "high",
    settings: [
      {
        id: "tool_permission",
        name: "Tool permissions",
        currentValue: "turbo",
        options: [
          { value: "turbo", name: "Turbo" },
          { value: "default", name: "Default" },
        ],
      },
    ],
    alive: () => true,
    prepare: () => {},
    run: async () => undefined,
    steer: async () => false,
    approve: async () => {},
    cancel: () => {},
    close: () => {},
  };
  owner["connect"] = async () => {
    // Verify pre-connect state.json preserved session_settings & interrupted metadata!
    const preConnect = object(parse(readFileSync(statePath, "utf8")));
    expect(preConnect).toMatchObject({
      status: "idle",
      revision: 10,
      turn_id: "turn-crash-9",
      last_turn_status: "interrupted",
      interrupted_recovery: true,
      last_error: { message: errorMsg },
      session_settings: { mode: "plan", tool_permission: "turbo" },
    });
    owner["native"] = mockAdapter;
  };

  try {
    await owner.initialize();

    const postInit = object(parse(readFileSync(statePath, "utf8")));
    expect(postInit).toMatchObject({
      status: "idle",
      revision: 11,
      pid: process.pid,
      turn_id: "turn-crash-9",
      last_turn_status: "interrupted",
      interrupted_recovery: true,
      last_error: { message: errorMsg },
      session_settings: { tool_permission: "turbo" },
    });

    // inspectOwner sees resumable idle state WITH lastTurnId + lastTurnStatus: "interrupted".
    expect(await inspectOwner(record)).toEqual({
      state: "idle",
      lastTurnId: "turn-crash-9",
      lastTurnStatus: "interrupted",
    });

    // thread/resume emits "error" notification with turnId for Rust failure_item_id dedupe and returns resumable "idle".
    const resumed = await owner.request("thread/resume", { threadId: THREAD });
    expect(resumed).toEqual({ thread: { id: THREAD, status: { type: "idle" } } });
    expect(notifications).toEqual([
      {
        method: "error",
        params: {
          willRetry: false,
          turnId: "turn-crash-9",
          error: { message: errorMsg },
        },
      },
    ]);

    // thread/turns/list exposes lastTurnStatus: "interrupted" + error payload.
    const turns = await owner.request("thread/turns/list", { threadId: THREAD });
    expect(turns).toEqual({
      data: [
        {
          id: "turn-crash-9",
          status: "interrupted",
          items: [],
          error: { message: errorMsg },
        },
      ],
      nextCursor: null,
    });
  } finally {
    owner.close();
  }

  // Clean intentional cancel (no interrupted_recovery / no last_error) must NOT emit "error" or add error field.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "cancelled",
      revision: 12,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-clean-cancel",
    }),
  );
  const cleanOwner = new Owner(harnessDir);
  const cleanNotices: Array<{ method: string; params: ObjectValue }> = [];
  cleanOwner["notify"] = (method, params) => cleanNotices.push({ method, params });
  cleanOwner["native"] = mockAdapter;
  try {
    expect(await cleanOwner.request("thread/resume", { threadId: THREAD })).toEqual({
      thread: { id: THREAD, status: { type: "idle" } },
    });
    expect(cleanNotices).toEqual([]);
    expect(await cleanOwner.request("thread/turns/list", { threadId: THREAD })).toEqual({
      data: [{ id: "turn-clean-cancel", status: "interrupted", items: [] }],
      nextCursor: null,
    });
  } finally {
    cleanOwner.close();
  }

  // Legacy status:"failed" without last_error must still return systemError with fallback error + turnId.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "failed",
      revision: 13,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-legacy-fail",
    }),
  );
  const failedOwner = new Owner(harnessDir);
  const failedNotices: Array<{ method: string; params: ObjectValue }> = [];
  failedOwner["notify"] = (method, params) => failedNotices.push({ method, params });
  failedOwner["native"] = mockAdapter;
  try {
    expect(await failedOwner.request("thread/resume", { threadId: THREAD })).toEqual({
      thread: { id: THREAD, status: { type: "systemError" } },
    });
    expect(failedNotices).toEqual([
      {
        method: "error",
        params: {
          willRetry: false,
          turnId: "turn-legacy-fail",
          error: { message: "The previous harness turn failed; inspect history before retrying" },
        },
      },
    ]);
  } finally {
    failedOwner.close();
  }
});

test("Owner self-heals after ENOSPC on history/state/queued, allows cancel under ENOSPC, and closes active turn on close()", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const statePath = join(harnessDir, "state.json");
  const queuedPath = join(harnessDir, "queued.json");

  const owner = new Owner(harnessDir);
  let cancelledNative = 0;
  const mockAdapter: NativeAdapter = {
    models: [
      {
        model: "m",
        displayName: "M",
        description: "",
        hidden: false,
        isDefault: true,
        inputModalities: ["text"],
        supportedReasoningEfforts: [],
        defaultReasoningEffort: "",
      },
    ],
    currentModel: "m",
    currentEffort: "",
    alive: () => true,
    prepare: () => {},
    run: async () => undefined,
    steer: async () => false,
    approve: async () => {},
    cancel: () => {
      cancelledNative++;
    },
    close: () => {},
  };
  owner["native"] = mockAdapter;
  owner["turn"] = "turn-enospc-1";
  owner["turnBoundary"]("turn-enospc-1", "task_started");
  owner["state"]("working");
  owner["queued"] = [[[{ type: "text", text: "queued item" }], "m", "", {}]];
  writeFileSync(queuedPath, JSON.stringify(owner["queued"]));
  owner["event"]({
    type: "assistant/message",
    seq: "msg-1",
    data: {
      message: { content: [{ type: "text", text: "partial before full disk" }] },
      delta: "partial before full disk",
    },
  });

  // 0. Active-turn queue append under disk failure must reject WITHOUT mutating this.queued.
  const savedQueued = join(harnessDir, "queued.saved");
  renameSync(queuedPath, savedQueued);
  mkdirSync(queuedPath);
  try {
    await expect(
      owner.request("turn/start", {
        threadId: THREAD,
        model: "m",
        effort: "",
        input: [{ type: "text", text: "must not silently enqueue" }],
      }),
    ).rejects.toThrow();
    expect(owner["queued"]).toHaveLength(1);

    // 1. Even if queued.json cannot be written during turn/interrupt, adapter.cancel() MUST still execute.
    await owner.request("turn/interrupt", { threadId: THREAD, turnId: "turn-enospc-1" });
    expect(cancelledNative).toBe(1);
    expect(owner["queuedDirty"]).toBe(true);
  } finally {
    rmSync(queuedPath, { recursive: true });
    renameSync(savedQueued, queuedPath);
  }

  // 2. Simulate disk failure blocking BOTH history.jsonl AND queued.json/state.json during finish().
  const savedHistory = join(harnessDir, "history.saved");
  const savedState = join(harnessDir, "state.saved");
  renameSync(historyPath, savedHistory);
  renameSync(statePath, savedState);
  mkdirSync(historyPath);
  mkdirSync(statePath);
  try {
    owner["finish"]("turn-enospc-1", "completed");
    expect(owner["turn"]).toBeUndefined();
    expect(owner["lastStatus"]).toBe("failed");
    expect(owner["missingTerminal"]).toBeDefined();
    expect(owner["stateDirty"]).toBe("failed");

    // Even while disk is STILL broken, thread/resume uses in-memory state (not stale disk state.json)!
    const notifications: Array<{ method: string; params: ObjectValue }> = [];
    owner["notify"] = (method, params) => {
      notifications.push({ method, params });
    };
    const resumedWhileBroken = await owner.request("thread/resume", { threadId: THREAD });
    expect(resumedWhileBroken).toEqual({
      thread: { id: THREAD, status: { type: "systemError" } },
    });
    expect(notifications[0]).toMatchObject({
      method: "error",
      params: { willRetry: false, turnId: "turn-enospc-1" },
    });
  } finally {
    rmSync(historyPath, { recursive: true });
    rmSync(statePath, { recursive: true });
    renameSync(savedHistory, historyPath);
    renameSync(savedState, statePath);
  }

  // 3. Disk recovers -> next initialize() heals history.jsonl, queued.json, and state.json automatically!
  expect(object(parse(readFileSync(statePath, "utf8"))).status).toBe("working");
  await owner.request("initialize", {});
  expect(owner["missingTerminal"]).toBeUndefined();
  expect(owner["queuedDirty"]).toBe(false);
  expect(owner["stateDirty"]).toBeUndefined();
  expect(object(parse(readFileSync(statePath, "utf8"))).status).toBe("failed");
  expect(parse(readFileSync(queuedPath, "utf8"))).toEqual([]);
  expect(historyTurn(record, "turn-enospc-1")).toMatchObject({
    reply: "partial before full disk",
    lastTurnStatus: "failed",
  });

  // 4. Graceful close() during an active turn writes task_aborted and updates state.json to cancelled.
  owner["turn"] = "turn-sigterm-2";
  owner["turnBoundary"]("turn-sigterm-2", "task_started");
  owner["state"]("working");
  owner.close();
  expect(object(parse(readFileSync(statePath, "utf8")))).toMatchObject({
    status: "cancelled",
    turn_id: "turn-sigterm-2",
    last_turn_status: "interrupted",
    interrupted_recovery: true,
  });
  expect(inspectHistoryTail(historyPath).lastBoundary).toMatchObject({
    type: "task_aborted",
    turnId: "turn-sigterm-2",
    failed: true,
  });
});

test("notificationFacts emits read-only dead-interrupted terminal fact matching live source and deduplicates after recovery", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const statePath = join(harnessDir, "state.json");
  const expectedSource = `kite-harness-${THREAD}:${sha256(JSON.stringify(record.reference))}`;

  // Case A: dead owner stuck at "working" with turn_id in state.json.
  const deadState = {
    protocol: 2,
    status: "working",
    revision: 4,
    pid: 999999,
    start_ticks: "dead-ticks",
    turn_id: "turn-dead-1",
  };
  writeFileSync(statePath, JSON.stringify(deadState));
  const mtimeBefore = statSync(statePath).mtimeMs;

  const deadFacts = array(object(await notificationFacts("none", false)).facts).map(object);
  expect(deadFacts).toHaveLength(1);
  expect(deadFacts[0]).toMatchObject({
    session_id: record.id,
    source: expectedSource,
    status: "cancelled",
    revision: 5,
    thread: THREAD,
    controls_known: false,
    lifecycle: true,
  });
  expect(string(deadFacts[0]?.controls)).toContain('"type":"task_aborted"');
  expect(string(deadFacts[0]?.controls)).toContain('"turn_id":"turn-dead-1"');
  // Strictly read-only: state.json untouched, history.jsonl not created.
  expect(statSync(statePath).mtimeMs).toBe(mtimeBefore);
  expect(existsSync(historyPath)).toBe(false);

  // forSessions=true (session-facts) must NOT report dead sessions as live agents.
  const sessionFacts = array(object(await notificationFacts("none", true)).facts).map(object);
  expect(sessionFacts).toEqual([]);

  // Case B: missing turn_id in state.json falls back read-only to unclosed task_started in history.jsonl.
  writeFileSync(statePath, JSON.stringify({ ...deadState, turn_id: null }));
  writeFileSync(
    historyPath,
    `${JSON.stringify({
      id: "turn-from-history:task_started",
      type: "event_msg",
      payload: { type: "task_started", turn_id: "turn-from-history", failed: false },
    })}\n`,
  );
  const fallbackFacts = array(object(await notificationFacts("none", false)).facts).map(object);
  expect(string(fallbackFacts[0]?.controls)).toContain('"turn_id":"turn-from-history"');

  // Case C: no turn_id anywhere emits status "cancelled" with empty controls (clears working without fabricating ID).
  rmSync(historyPath);
  const noTurnFacts = array(object(await notificationFacts("none", false)).facts).map(object);
  expect(noTurnFacts[0]).toMatchObject({ status: "cancelled", controls: "" });

  // Case D: after recovery & live owner cold-start into status "idle" + last_turn_status "interrupted",
  // live notificationFacts emits the EXACT SAME source + turn_id terminal control for Ledger dedupe.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "idle",
      revision: 6,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: "turn-dead-1",
      last_turn_status: "interrupted",
      interrupted_recovery: true,
    }),
  );
  await listenSocket(join(harnessDir, "owner.sock"));
  const liveFacts = array(object(await notificationFacts("none", false)).facts).map(object);
  expect(liveFacts).toHaveLength(1);
  expect(liveFacts[0]).toMatchObject({
    session_id: record.id,
    source: expectedSource,
    status: "idle",
    lifecycle: true,
  });
  expect(string(liveFacts[0]?.controls)).toContain('"type":"task_aborted"');
  expect(string(liveFacts[0]?.controls)).toContain('"turn_id":"turn-dead-1"');

  // Guard: while live status is "working", last_turn_status must NOT inject a premature terminal control.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 7,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: "turn-live-2",
      last_turn_status: "interrupted",
    }),
  );
  const workingFacts = array(object(await notificationFacts("none", false)).facts).map(object);
  expect(workingFacts[0]?.status).toBe("working");
  expect(string(workingFacts[0]?.controls)).not.toContain("turn-live-2");
});

test("questionRecords preserves explicit failed:true even without error object, and Dsh.alive() detects closed/signal-killed RPC", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  writeFileSync(
    historyPath,
    `${JSON.stringify({
      id: "t-fail:task_complete",
      type: "event_msg",
      payload: { type: "task_complete", turn_id: "t-fail", failed: true },
    })}\n`,
  );
  const controls = (await questionRecords(historyPath)).toString();
  expect(controls).toContain('"turn_id":"t-fail"');
  expect(controls).toContain('"failed":true');

  const dsh = new Dsh({
    command: ["dsh"],
    cwd: root,
    model: "m",
    route: "r",
    event: () => {},
    permission: () => {},
    persist: () => {},
  });
  try {
    expect(dsh.alive()).toBe(false);
    // Simulate a closed RPC transport whose child.exitCode is still null (e.g. killed by signal).
    (
      dsh as unknown as {
        rpc: { child: { exitCode: number | null }; alive: () => boolean; close: () => void };
      }
    ).rpc = {
      child: { exitCode: null },
      alive: () => false,
      close: () => {},
    };
    expect(dsh.alive()).toBe(false);
  } finally {
    dsh.close();
  }
});

test("inspectHistoryTail and recoverInterruptedHarness handle >64 KiB lines, multi-byte UTF-8 across chunk boundaries, multi-chunk kite_stream, and single torn line with no newline", async () => {
  const historyPath = join(harnessDir, "history.jsonl");
  const statePath = join(harnessDir, "state.json");

  // 1. Single torn line with no newline -> truncated cleanly to 0 bytes, and state repaired.
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 1,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-single-torn",
    }),
  );
  writeFileSync(historyPath, '{"id":"only-torn-line","type":"event_msg"');
  const tornOnly = inspectHistoryTail(historyPath);
  expect(tornOnly).toMatchObject({ exists: true, validEnd: 0, truncated: true });
  const recoveredSingle = await recoverInterruptedHarness(harnessDir);
  expect(recoveredSingle).toMatchObject({
    recovered: true,
    closedTurnId: "turn-single-torn",
    status: "cancelled",
  });
  expect(readHistoryLines(historyPath)).toHaveLength(1);
  expect(readHistoryLines(historyPath)[0]).toMatchObject({
    id: "turn-single-torn:task_aborted",
    type: "event_msg",
  });

  // 2. >64 KiB user message + multi-byte UTF-8 ("华😀") spanning 64 KiB chunk boundaries + multi-chunk kite_stream + torn tail.
  const largeUserText = "华😀".repeat(12_000); // ~84 KiB UTF-8 (> 64 KiB SCAN_CHUNK)
  const chunk1Text = "中🚀".repeat(6_000); // ~42 KiB UTF-8
  const chunk2Text = "文🎉".repeat(6_000); // ~42 KiB UTF-8 (forces kite_stream run to cross 64 KiB boundary)
  writeFileSync(
    statePath,
    JSON.stringify({
      protocol: 2,
      status: "working",
      revision: 5,
      pid: 999999,
      start_ticks: "dead-ticks",
      turn_id: "turn-large-utf8",
    }),
  );
  writeFileSync(
    historyPath,
    `${[
      JSON.stringify({
        id: "turn-large-utf8:task_started",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-large-utf8", failed: false },
      }),
      JSON.stringify({
        id: "turn-large-utf8:user",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "text", text: largeUserText }],
        },
      }),
      JSON.stringify({
        id: "epoch:big-stream",
        type: "kite_stream",
        payload: { prefix: [], text: chunk1Text },
      }),
      JSON.stringify({
        id: "epoch:big-stream",
        type: "kite_stream",
        payload: { text: chunk2Text },
      }),
    ].join("\n")}\n{"id":"torn-after-utf8","partial":"华`,
  );
  expect(statSync(historyPath).size).toBeGreaterThan(128 * 1024);

  const bigResult = await recoverInterruptedHarness(harnessDir);
  expect(bigResult).toMatchObject({
    recovered: true,
    materializedStream: true,
    closedTurnId: "turn-large-utf8",
    status: "cancelled",
  });
  expect(bigResult.truncatedBytes).toBeGreaterThan(0);

  const turn = historyTurn(record, "turn-large-utf8");
  expect(turn).toMatchObject({
    turnId: "turn-large-utf8",
    lastTurnStatus: "interrupted",
    stopReason: "cancelled",
  });
  expect(turn?.reply).toBe(`${chunk1Text}${chunk2Text}`);
  expect(turn?.reply).not.toContain("\ufffd");
});
