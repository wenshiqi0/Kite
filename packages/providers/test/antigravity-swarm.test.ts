import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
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
    expect(parser?.activity).toBe("Run parser unit tests");
    expect(parser?.activity_kind).toBe("tool");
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
});
