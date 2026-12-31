import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  readAntigravitySwarm,
  readAntigravitySwarmMemberTranscript,
} from "../src/antigravity-swarm";

const THREAD_COORD = "11111111-1111-4111-8111-111111111111";
const THREAD_WORKER = "22222222-2222-4222-8222-222222222222";
const THREAD_EMPTY = "33333333-3333-4333-8333-333333333333";

const CONV_COORD = "aaaa1111-1111-4111-8111-aaaaaaaaaaaa";
const CONV_PARSER = "bbbb2222-2222-4222-8222-bbbbbbbbbbbb";
const CONV_VERIFIER = "cccc3333-3333-4333-8333-cccccccccccc";
const CONV_KILLED = "dddd4444-4444-4444-8444-dddddddddddd";
const CONV_EMPTY = "eeee5555-5555-4555-8555-eeeeeeeeeeee";

let tempRoot = "";
let harnessDir = "";
let agyDir = "";
const prevEnv: Record<string, string | undefined> = {};

function writeHarness(thread: string, nativeSessionId?: string) {
  const dir = join(harnessDir, thread);
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "session.json"),
    JSON.stringify({
      id: `session-${thread.slice(0, 8)}`,
      thread,
      provider: "antigravity",
      route: "",
      cwd: "/tmp",
      title: "Test Swarm",
      command: ["agy", "acp"],
      model: "",
    }),
  );
  if (nativeSessionId) {
    writeFileSync(
      join(dir, "native.json"),
      JSON.stringify({ sessionId: nativeSessionId, hasHistory: true, restorable: true }),
    );
  }
}

function writeTranscript(convId: string, steps: Record<string, unknown>[]) {
  const dir = join(agyDir, "brain", convId, ".system_generated", "logs");
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "transcript.jsonl"),
    `${steps.map((s) => JSON.stringify(s)).join("\n")}\n`,
  );
}

beforeEach(() => {
  tempRoot = mkdtempSync(join(tmpdir(), "kite-agy-swarm-test-"));
  harnessDir = join(tempRoot, "harnesses");
  agyDir = join(tempRoot, "antigravity-cli");
  mkdirSync(join(agyDir, "brain"), { recursive: true });
  prevEnv.KITE_HARNESS_STATE_DIR = process.env.KITE_HARNESS_STATE_DIR;
  prevEnv.KITE_ANTIGRAVITY_DATA_DIR = process.env.KITE_ANTIGRAVITY_DATA_DIR;
  process.env.KITE_HARNESS_STATE_DIR = harnessDir;
  process.env.KITE_ANTIGRAVITY_DATA_DIR = agyDir;
});

afterEach(() => {
  if (prevEnv.KITE_HARNESS_STATE_DIR === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
  else process.env.KITE_HARNESS_STATE_DIR = prevEnv.KITE_HARNESS_STATE_DIR;
  if (prevEnv.KITE_ANTIGRAVITY_DATA_DIR === undefined) delete process.env.KITE_ANTIGRAVITY_DATA_DIR;
  else process.env.KITE_ANTIGRAVITY_DATA_DIR = prevEnv.KITE_ANTIGRAVITY_DATA_DIR;
  rmSync(tempRoot, { recursive: true, force: true });
});

describe("antigravity-swarm", () => {
  test("returns empty snapshot when no native session or swarm exists", () => {
    writeHarness(THREAD_EMPTY);
    const noNative = readAntigravitySwarm(THREAD_EMPTY);
    expect(noNative.status).toBe("empty");
    expect(noNative.members).toEqual([]);

    writeHarness(THREAD_EMPTY, CONV_EMPTY);
    const noSwarm = readAntigravitySwarm(THREAD_EMPTY);
    expect(noSwarm.status).toBe("empty");
    expect(noSwarm.conversation_id).toBe(CONV_EMPTY);
  });

  test("reads full swarm snapshot, hive threads, channels, activity, etag and paging", () => {
    writeHarness(THREAD_COORD, CONV_COORD);
    writeHarness(THREAD_WORKER, CONV_PARSER);

    const swarmDir = join(agyDir, "brain", CONV_COORD, ".system_generated", "swarm");
    mkdirSync(swarmDir, { recursive: true });
    writeFileSync(
      join(swarmDir, "swarm.json"),
      JSON.stringify({ version: 1, backend: "local", swarm_id: CONV_COORD }),
    );
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "Refactor Parser & Tests",
        members: {
          coordinator: {
            conversation_id: CONV_COORD,
            role: "coordinator",
            model: "gemini-4-neon-xhigh",
            wake_mode: "mentions",
            last_read_seq: 2,
            killed: false,
          },
          parser: {
            conversation_id: CONV_PARSER,
            role: "worker",
            model: "gemini-4-neon-xhigh",
            workspace_mode: "share",
            wake_mode: "working",
            last_read_seq: 3,
            killed: false,
          },
          verifier: {
            conversation_id: CONV_VERIFIER,
            role: "worker",
            model: "gemini-4-neon-xhigh",
            wake_mode: "mentions",
            last_read_seq: 1,
            killed: false,
          },
          retired: {
            conversation_id: CONV_KILLED,
            role: "worker",
            model: "gemini-4-neon-xhigh",
            wake_mode: "working",
            last_read_seq: 1,
            killed: true,
          },
        },
      }),
    );
    writeFileSync(
      join(swarmDir, "plan.json"),
      JSON.stringify({
        goal: {
          title: "Refactor parser cleanly",
          line: "Rewrite tokenizer and verify all regressions.",
        },
        tasks: {
          parser: "Implement streaming tokenizer",
          verifier: "Run full parser regression suite",
        },
        threads: [
          {
            id: "t-core",
            title: "Tokenizer Core",
            goal: "Zero-copy streaming tokens",
            tasks: ["parser", "verifier"],
          },
        ],
      }),
    );
    const boardRows = [
      {
        seq: 1,
        agent: "coordinator",
        text: "@parser Please implement the streaming tokenizer.",
        time: "2026-12-10 10:00:00",
      },
      {
        seq: 2,
        agent: "coordinator",
        text: "created #parser",
        time: "2026-12-10 10:00:10",
        control: { op: "create", channel: "parser", topic: "Tokenizer work" },
      },
      {
        seq: 3,
        agent: "verifier",
        channel: "parser",
        text: "@parser Could you share the new token API?",
        time: "2026-12-10 10:01:00",
      },
      {
        seq: 4,
        agent: "coordinator",
        text: "@all Remember to keep public signatures unchanged.",
        time: "2026-12-10 10:02:00",
      },
    ];
    writeFileSync(
      join(swarmDir, "board.jsonl"),
      `${boardRows.map((r) => JSON.stringify(r)).join("\n")}\n`,
    );

    // Coordinator ended turn with a question for the user -> needs_you.
    writeTranscript(CONV_COORD, [
      {
        step_index: 0,
        type: "USER_INPUT",
        content: "<USER_REQUEST>\nStart swarm\n</USER_REQUEST>",
      },
      {
        step_index: 1,
        type: "PLANNER_RESPONSE",
        content: "Swarm is running. Should we also include fuzz tests?",
      },
    ]);
    // Parser is actively working on a command.
    writeTranscript(CONV_PARSER, [
      { step_index: 0, type: "USER_INPUT", content: "You own parser.rs." },
      {
        step_index: 1,
        type: "PLANNER_RESPONSE",
        content: "Running parser tests now.",
        tool_calls: [
          {
            name: "run_command",
            args: { CommandLine: '"cargo test"', toolSummary: '"Run parser unit tests"' },
          },
        ],
      },
    ]);
    // Verifier is parked waiting on @parser.
    writeTranscript(CONV_VERIFIER, [
      { step_index: 0, type: "USER_INPUT", content: "You are verifier." },
      {
        step_index: 1,
        type: "PLANNER_RESPONSE",
        tool_calls: [{ name: "swarm_wait", args: { since: "3" } }],
      },
      { step_index: 2, type: "GENERIC", status: "DONE", content: "parked" },
    ]);

    const snap = readAntigravitySwarm(THREAD_COORD, { tail: 2 });
    expect(snap.status).toBe("ready");
    expect(snap.title).toBe("Refactor Parser & Tests");
    expect(snap.current_member).toBe("coordinator");
    expect(snap.head_seq).toBe(4);
    expect(snap.total_messages).toBe(4);
    expect(snap.messages_offset).toBe(2);
    expect(snap.messages.map((m) => m.seq)).toEqual([3, 4]);
    expect(snap.unread_after_seq).toBe(2);
    expect(snap.channels.map((c) => c.name)).toEqual(["main", "parser"]);
    expect(snap.goal?.title).toBe("Refactor parser cleanly");
    expect(snap.counts.active).toBe(1);
    expect(snap.counts.waiting).toBe(2);
    expect(snap.counts.killed).toBe(1);

    const parser = snap.members.find((m) => m.name === "parser");
    expect(parser?.status).toBe("working");
    expect(parser?.activity).toBe("");
    expect(parser?.activity_kind).toBe("tool");
    expect(parser?.activity_tool).toEqual({
      name: "run_command",
      arguments: JSON.stringify({
        CommandLine: "cargo test",
        toolSummary: "Run parser unit tests",
      }),
    });
    expect(parser?.steps).toBe(2);

    const verifier = snap.members.find((m) => m.name === "verifier");
    expect(verifier?.status).toBe("waiting_on");
    expect(verifier?.waiting_on).toBe("parser");
    expect(verifier?.parked).toBe(true);

    const coord = snap.members.find((m) => m.name === "coordinator");
    expect(coord?.status).toBe("needs_you");
    expect(snap.alerts.some((a) => a.kind === "needs_you")).toBe(true);

    expect(snap.threads.length).toBe(2); // t-core + _other (retired)
    expect(snap.threads[0]?.id).toBe("t-core");
    expect(snap.threads[0]?.members).toEqual(["parser", "verifier"]);

    // Unchanged fast-path with matching ETag.
    const unchanged = readAntigravitySwarm(THREAD_COORD, { etag: snap.etag, tail: 2 });
    expect(unchanged.status).toBe("unchanged");
    expect(unchanged.etag).toBe(snap.etag);

    // Earlier page via before offset.
    const older = readAntigravitySwarm(THREAD_COORD, { before: 2, tail: 2 });
    expect(older.messages.map((m) => m.seq)).toEqual([1, 2]);
    expect(older.messages_offset).toBe(0);

    // Worker reverse lookup finds the same swarm and identifies current_member as "parser".
    const fromWorker = readAntigravitySwarm(THREAD_WORKER);
    expect(fromWorker.status).toBe("ready");
    expect(fromWorker.swarm_id).toBe(CONV_COORD);
    expect(fromWorker.current_member).toBe("parser");
  });

  test("reads scoped member transcript and rejects members outside the swarm", () => {
    writeHarness(THREAD_COORD, CONV_COORD);
    const swarmDir = join(agyDir, "brain", CONV_COORD, ".system_generated", "swarm");
    mkdirSync(swarmDir, { recursive: true });
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "Inspect Test",
        members: {
          coordinator: { conversation_id: CONV_COORD, role: "coordinator", killed: false },
          parser: { conversation_id: CONV_PARSER, role: "worker", killed: false },
        },
      }),
    );
    writeTranscript(CONV_PARSER, [
      {
        step_index: 0,
        type: "USER_INPUT",
        content:
          "<swarm_worker>rules</swarm_worker>\n<USER_REQUEST>\nFix lexer bug\n</USER_REQUEST>",
      },
      {
        step_index: 1,
        type: "PLANNER_RESPONSE",
        content: "Inspecting lexer.rs",
        tool_calls: [{ name: "read_file", args: { Path: '"/src/lexer.rs"' } }],
      },
      {
        step_index: 2,
        type: "GENERIC",
        status: "DONE",
        content: "fn lex() {}",
      },
      {
        step_index: 3,
        type: "PLANNER_RESPONSE",
        content: "All tests pass.",
      },
    ]);

    const tr = readAntigravitySwarmMemberTranscript(THREAD_COORD, "parser");
    expect(tr.member).toBe("parser");
    expect(tr.items.length).toBe(4);
    expect(tr.items[0]?.role).toBe("user");
    expect(tr.items[0]?.text).toBe("Fix lexer bug");
    expect(tr.items[1]?.role).toBe("assistant");
    expect(tr.items[1]?.intermediate).toBe(true);
    expect(tr.items[2]?.role).toBe("tool");
    expect(tr.items[2]?.tool?.name).toBe("read_file");
    expect(tr.items[2]?.tool?.complete).toBe(true);
    expect(tr.items[2]?.tool?.output).toBe("fn lex() {}");
    expect(tr.items[3]?.role).toBe("assistant");
    expect(tr.items[3]?.text).toBe("All tests pass.");

    expect(() => readAntigravitySwarmMemberTranscript(THREAD_COORD, "unknown")).toThrow();
    expect(() => readAntigravitySwarmMemberTranscript(THREAD_COORD, "../etc")).toThrow();
  });

  test("fires stuck and tool-error alerts on schedule with unchanged files and cached etag", () => {
    writeHarness(THREAD_COORD, CONV_COORD);
    const swarmDir = join(agyDir, "brain", CONV_COORD, ".system_generated", "swarm");
    mkdirSync(swarmDir, { recursive: true });
    writeFileSync(
      join(swarmDir, "swarm.json"),
      JSON.stringify({ version: 1, backend: "local", swarm_id: CONV_COORD }),
    );
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "Stall Timing Test",
        members: {
          coordinator: {
            conversation_id: CONV_COORD,
            role: "coordinator",
            wake_mode: "mentions",
            killed: false,
          },
          parser: {
            conversation_id: CONV_PARSER,
            role: "worker",
            wake_mode: "working",
            killed: false,
          },
        },
      }),
    );

    const parserTranscript = join(
      agyDir,
      "brain",
      CONV_PARSER,
      ".system_generated",
      "logs",
      "transcript.jsonl",
    );
    const workingSteps = [
      { step_index: 0, type: "USER_INPUT", content: "fixture" },
      { step_index: 1, type: "PLANNER_RESPONSE", tool_calls: [{ name: "read_file", args: {} }] },
    ];

    // 1. Working member with no new logs crosses the 10-minute stuck threshold.
    writeTranscript(CONV_PARSER, workingSteps);
    const startNow = Math.trunc(statSync(parserTranscript).mtimeMs) + 10;
    const initial = readAntigravitySwarm(THREAD_COORD, { nowMs: startNow });
    expect(initial.status).toBe("ready");
    expect(initial.members.find((m) => m.name === "parser")?.status).toBe("working");
    expect(initial.alerts).toEqual([]);
    expect(initial.etag).toContain(":");

    // Before threshold: fast-path unchanged preserves the deadline-bearing ETag.
    const mid = readAntigravitySwarm(THREAD_COORD, {
      nowMs: startNow + 5 * 60 * 1000,
      etag: initial.etag,
    });
    expect(mid.status).toBe("unchanged");
    expect(mid.etag).toBe(initial.etag);

    // After 10m threshold with unchanged files: ETag expires and raises stuck alert.
    const stuckAt = startNow + 10 * 60 * 1000 + 10_000;
    const stuckCached = readAntigravitySwarm(THREAD_COORD, { nowMs: stuckAt, etag: mid.etag });
    const stuckForced = readAntigravitySwarm(THREAD_COORD, { nowMs: stuckAt });
    expect(stuckCached.status).toBe("ready");
    expect(stuckCached.members.find((m) => m.name === "parser")?.status).toBe("issue");
    expect(stuckCached.members.find((m) => m.name === "parser")?.issue_kind).toBe("stuck");
    expect(stuckCached.members.find((m) => m.name === "parser")?.issue_detail).toBe(
      "No progress for 10m",
    );
    expect(stuckCached.alerts.map((a) => a.kind)).toEqual(["stuck"]);
    expect(stuckCached.etag).not.toBe(initial.etag);
    expect(stuckCached.etag).toBe(stuckForced.etag);

    // Minute increment refreshes stuck duration without new logs.
    const stuckStillSameMin = readAntigravitySwarm(THREAD_COORD, {
      nowMs: stuckAt + 20_000,
      etag: stuckCached.etag,
    });
    expect(stuckStillSameMin.status).toBe("unchanged");
    const stuckNextMin = readAntigravitySwarm(THREAD_COORD, {
      nowMs: startNow + 11 * 60 * 1000 + 10_000,
      etag: stuckStillSameMin.etag,
    });
    expect(stuckNextMin.status).toBe("ready");
    expect(stuckNextMin.members.find((m) => m.name === "parser")?.issue_detail).toBe(
      "No progress for 11m",
    );

    // 2. Member whose last tool step errored crosses the 60s settle threshold.
    writeTranscript(CONV_PARSER, [
      ...workingSteps,
      { step_index: 2, type: "GENERIC", status: "ERROR", content: "read failed" },
    ]);
    const errStart = Math.trunc(statSync(parserTranscript).mtimeMs) + 10;
    const errInitial = readAntigravitySwarm(THREAD_COORD, { nowMs: errStart });
    expect(errInitial.status).toBe("ready");
    expect(errInitial.members.find((m) => m.name === "parser")?.status).toBe("working");
    expect(errInitial.alerts).toEqual([]);

    const errBeforeSettle = readAntigravitySwarm(THREAD_COORD, {
      nowMs: errStart + 30_000,
      etag: errInitial.etag,
    });
    expect(errBeforeSettle.status).toBe("unchanged");

    const errAfterSettle = readAntigravitySwarm(THREAD_COORD, {
      nowMs: errStart + 61_000,
      etag: errBeforeSettle.etag,
    });
    const errForced = readAntigravitySwarm(THREAD_COORD, { nowMs: errStart + 61_000 });
    expect(errAfterSettle.status).toBe("ready");
    expect(errAfterSettle.members.find((m) => m.name === "parser")?.status).toBe("issue");
    expect(errAfterSettle.members.find((m) => m.name === "parser")?.issue_kind).toBe("error");
    expect(errAfterSettle.alerts.map((a) => a.kind)).toEqual(["error"]);
    expect(errAfterSettle.etag).not.toBe(errInitial.etag);
    expect(errAfterSettle.etag).toBe(errForced.etag);
    // Once settled, no further time-based invalidation occurs without file changes.
    expect(errAfterSettle.etag).not.toContain(":");
    const errLater = readAntigravitySwarm(THREAD_COORD, {
      nowMs: errStart + 30 * 60 * 1000,
      etag: errAfterSettle.etag,
    });
    expect(errLater.status).toBe("unchanged");
  });

  test("streams and paginates boards over 8 MiB within the 2 MiB bridge payload limit", () => {
    const RUST_MAX_SWARM_BYTES = 2 * 1024 * 1024;
    writeHarness(THREAD_COORD, CONV_COORD);
    const swarmDir = join(agyDir, "brain", CONV_COORD, ".system_generated", "swarm");
    mkdirSync(swarmDir, { recursive: true });
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "Large Board Swarm",
        members: {
          coordinator: { conversation_id: CONV_COORD, role: "coordinator", killed: false },
          parser: { conversation_id: CONV_PARSER, role: "worker", killed: false },
        },
      }),
    );

    const boardPath = join(swarmDir, "board.jsonl");
    const makeBoard = (count: number, bodyLen: number) => {
      const lines: string[] = [];
      for (let i = 1; i <= count; i++) {
        lines.push(
          JSON.stringify({
            seq: i,
            agent: "parser",
            text: `msg-${i}-${"z".repeat(bodyLen)}`,
            time: "2026-12-10 10:01:00",
          }),
        );
      }
      writeFileSync(boardPath, `${lines.join("\n")}\n`);
    };

    // 1. 200 x 12 KiB (~2.41 MiB board): single tail page shrinks to fit under 2 MiB and pages back to 0.
    makeBoard(200, 12_000);
    expect(statSync(boardPath).size).toBeGreaterThan(RUST_MAX_SWARM_BYTES);
    const seen200: number[] = [];
    let cursor: number | undefined;
    while (true) {
      const page = readAntigravitySwarm(
        THREAD_COORD,
        cursor === undefined ? {} : { before: cursor },
      );
      expect(page.status).toBe("ready");
      expect(page.total_messages).toBe(200);
      expect(page.messages.length).toBeGreaterThan(0);
      expect(Buffer.byteLength(JSON.stringify(page))).toBeLessThanOrEqual(RUST_MAX_SWARM_BYTES);
      const expectedEnd = cursor ?? 200;
      expect(page.messages_offset + page.messages.length).toBe(expectedEnd);
      seen200.unshift(...page.messages.map((m) => m.seq));
      if (page.messages_offset === 0) break;
      cursor = page.messages_offset;
    }
    expect(seen200.length).toBe(200);
    expect(seen200[0]).toBe(1);
    expect(seen200[199]).toBe(200);

    // 2. 900 x 10 KiB (> 8 MiB board): full reverse pagination without dropping any message.
    makeBoard(900, 10_000);
    expect(statSync(boardPath).size).toBeGreaterThan(8 * 1024 * 1024);
    const seen900: number[] = [];
    cursor = undefined;
    let pages = 0;
    while (true) {
      const page = readAntigravitySwarm(
        THREAD_COORD,
        cursor === undefined ? {} : { before: cursor },
      );
      pages++;
      expect(page.status).toBe("ready");
      expect(page.total_messages).toBe(900);
      expect(page.head_seq).toBe(900);
      expect(page.messages.length).toBeGreaterThan(0);
      expect(Buffer.byteLength(JSON.stringify(page))).toBeLessThanOrEqual(RUST_MAX_SWARM_BYTES);
      const expectedEnd = cursor ?? 900;
      expect(page.messages_offset + page.messages.length).toBe(expectedEnd);
      seen900.unshift(...page.messages.map((m) => m.seq));
      if (page.messages_offset === 0) break;
      cursor = page.messages_offset;
      expect(pages).toBeLessThan(20);
    }
    expect(seen900.length).toBe(900);
    for (let i = 0; i < 900; i++) {
      expect(seen900[i]).toBe(i + 1);
    }

    const channels = Array.from({ length: 80 }, (_, index) =>
      JSON.stringify({
        seq: index + 1,
        agent: "parser",
        control: { op: "create", channel: `chan-${index}`, topic: "界".repeat(12000) },
      }),
    );
    writeFileSync(boardPath, `${channels.join("\n")}\n`);
    const manyChannels = readAntigravitySwarm(THREAD_COORD);
    expect(manyChannels.total_messages).toBe(80);
    expect(manyChannels.channels.length).toBe(64);
    expect(Buffer.byteLength(JSON.stringify(manyChannels))).toBeLessThan(RUST_MAX_SWARM_BYTES);
  });

  test("handles 300-message burst pagination, UTF-8 chunk boundaries, oversized lines, and symlink containment", () => {
    writeHarness(THREAD_COORD, CONV_COORD);
    const swarmDir = join(agyDir, "brain", CONV_COORD, ".system_generated", "swarm");
    mkdirSync(swarmDir, { recursive: true });
    writeFileSync(
      join(swarmDir, "members.json"),
      JSON.stringify({
        title: "Burst & Boundary Swarm",
        members: {
          coordinator: { conversation_id: CONV_COORD, role: "coordinator", killed: false },
          parser: { conversation_id: CONV_PARSER, role: "worker", killed: false },
        },
      }),
    );

    const boardPath = join(swarmDir, "board.jsonl");
    const writeShortRows = (n: number) => {
      const lines = Array.from({ length: n }, (_, i) =>
        JSON.stringify({
          seq: i + 1,
          agent: "parser",
          text: `post-${i + 1}`,
          time: "2026-12-10 10:01:00",
        }),
      );
      writeFileSync(boardPath, `${lines.join("\n")}\n`);
    };

    // 200 -> 500 burst (+300 messages): backend paginates cleanly across 500 -> 300 -> 100 -> 0.
    writeShortRows(200);
    const poll1 = readAntigravitySwarm(THREAD_COORD);
    expect(poll1.total_messages).toBe(200);
    expect(poll1.messages_offset).toBe(0);
    expect(poll1.messages.length).toBe(200);

    writeShortRows(500);
    const poll2 = readAntigravitySwarm(THREAD_COORD, { etag: poll1.etag });
    expect(poll2.status).toBe("ready");
    expect(poll2.total_messages).toBe(500);
    expect(poll2.messages_offset).toBe(300);
    expect(poll2.messages[0]?.seq).toBe(301);
    expect(poll2.messages[199]?.seq).toBe(500);

    const middle = readAntigravitySwarm(THREAD_COORD, { before: poll2.messages_offset });
    expect(middle.messages_offset).toBe(100);
    expect(middle.messages[0]?.seq).toBe(101);
    expect(middle.messages[199]?.seq).toBe(300);

    const earliest = readAntigravitySwarm(THREAD_COORD, { before: middle.messages_offset });
    expect(earliest.messages_offset).toBe(0);
    expect(earliest.messages[0]?.seq).toBe(1);
    expect(earliest.messages[99]?.seq).toBe(100);

    // Multi-byte UTF-8 across 64 KiB chunk boundary + skipped >1 MiB line stay intact.
    const utf8Filler = "蜜蜂🐝测试".repeat(4500); // > 64 KiB multi-byte payload
    const oversizedLine = `${JSON.stringify({ seq: 2, agent: "parser", text: "x".repeat(1_100_000) })}`;
    writeFileSync(
      boardPath,
      `${[
        JSON.stringify({ seq: 1, agent: "parser", text: utf8Filler, time: "2026-12-10 10:01:00" }),
        oversizedLine,
        JSON.stringify({
          seq: 3,
          agent: "parser",
          text: "after-oversized",
          time: "2026-12-10 10:02:00",
        }),
      ].join("\n")}\n`,
    );
    const utf8Snap = readAntigravitySwarm(THREAD_COORD);
    expect(utf8Snap.total_messages).toBe(2);
    expect(utf8Snap.messages[0]?.text).toBe(utf8Filler);
    expect(utf8Snap.messages[1]?.text).toBe("after-oversized");

    // Symlink escaping brain directory is rejected.
    const outsideFile = join(tempRoot, "outside-board.jsonl");
    writeFileSync(
      outsideFile,
      `${JSON.stringify({ seq: 1, agent: "parser", text: "secret", time: "2026-12-10 10:01:00" })}\n`,
    );
    rmSync(boardPath);
    symlinkSync(outsideFile, boardPath);
    const escapedSnap = readAntigravitySwarm(THREAD_COORD);
    expect(escapedSnap.status).toBe("ready");
    expect(escapedSnap.total_messages).toBe(0);
    expect(escapedSnap.messages).toEqual([]);
  });
});
