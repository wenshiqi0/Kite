// biome-ignore-all lint/complexity/useLiteralKeys: Verify Owner's private state in isolated integrity tests.
import { Database } from "bun:sqlite";
import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import {
  array,
  type Catalog,
  type ObjectValue,
  object,
  optionalString,
  parse,
  string,
} from "@kite/protocol";
import { atomic, lines as readLines } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";
import { AcpControl } from "../src/acp-control";
import { historyTurn } from "../src/acp-history";
import { chunkWorkspaceUpdate } from "../src/catalog-watch";
import { historyProjection, previewArguments, sourceLine } from "../src/history";
import { resolveHistorySource } from "../src/history-source";
import { historyRows } from "../src/managed-history";
import { AcpAdapter } from "../src/native/acp";
import { Dsh } from "../src/native/dsh";
import { Pi } from "../src/native/pi";
import { nativeHistoryFile, nativeRecords } from "../src/native-history";
import { Owner } from "../src/owner";
import { extractOutputAnchor, INLINE_TOOL_BYTES } from "../src/tool-preview";
import { workspaceSampler } from "../src/workspace-watch";

let root = "";
let savedEnv: Record<string, string | undefined> = {};

beforeEach(() => {
  savedEnv = {
    HOME: process.env.HOME,
    CODEX_HOME: process.env.CODEX_HOME,
    CLAUDE_CONFIG_DIR: process.env.CLAUDE_CONFIG_DIR,
    KITE_HARNESS_STATE_DIR: process.env.KITE_HARNESS_STATE_DIR,
    KITE_DISABLE_FALLBACK_TITLE: process.env.KITE_DISABLE_FALLBACK_TITLE,
  };
  root = mkdtempSync(join(tmpdir(), "kite-integrity-tools-"));
  process.env.HOME = root;
  process.env.CODEX_HOME = join(root, ".codex");
  process.env.CLAUDE_CONFIG_DIR = join(root, ".claude");
  process.env.KITE_HARNESS_STATE_DIR = join(root, "harnesses");
  process.env.KITE_DISABLE_FALLBACK_TITLE = "1";
});

afterEach(() => {
  for (const [k, v] of Object.entries(savedEnv)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(root, { recursive: true, force: true });
});

function parseProjection(body: Buffer): { page: ObjectValue; rows: ObjectValue[] } {
  const text = body.toString("utf8");
  const first = text.indexOf("\n");
  const second = text.indexOf("\n", first + 1);
  const controlsSize = Number(text.slice(first + 1, second));
  const lines = text
    .slice(second + 1 + controlsSize)
    .trimEnd()
    .split("\n")
    .filter(Boolean);
  const page = object(parse(lines[0] ?? "{}"));
  const rows = lines.slice(1).map((line) => object(parse(line)));
  return { page, rows };
}

const msgLine = (id: string, text: string) =>
  `${JSON.stringify({
    type: "response_item",
    payload: { type: "message", role: "assistant", id, content: [{ type: "text", text }] },
  })}\n`;

describe("Issue 1 — History, Provider & Owner Message Integrity", () => {
  test("B-C1: history follow with since set handles >64 rows and >64 KiB contiguously", async () => {
    const file = join(root, "burst.jsonl");
    writeFileSync(file, msgLine("m0", "initial"));
    const first = parseProjection(
      await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
    );
    const sinceCursor = string(first.page.end);

    // Append 120 rows totaling > 160 KiB (>64 rows AND >64 KiB old cap, <512 KiB new budget).
    const burst = Array.from({ length: 120 }, (_, i) =>
      msgLine(`m${i + 1}`, `burst-${i + 1}-${"a".repeat(1200)}`),
    ).join("");
    appendFileSync(file, burst);

    const follow = parseProjection(
      await historyProjection(file, undefined, undefined, "codex", sinceCursor, "", true),
    );
    expect(follow.rows).toHaveLength(120);
    expect(string(follow.page.start).split(":")[2]).toBe(sinceCursor.split(":")[2]);
    expect(follow.rows.map((r) => optionalObject(r.payload).id)).toEqual(
      Array.from({ length: 120 }, (_, i) => `m${i + 1}`),
    );
  });

  test("B-C2: empty after page stops at lastCompletePos before an incomplete trailing line", async () => {
    const file = join(root, "partial.jsonl");
    writeFileSync(file, msgLine("m1", "first"));
    const initial = parseProjection(
      await historyProjection(file, undefined, undefined, "codex", "latest", "", true),
    );
    const boundary = string(initial.page.end);

    // Append a non-display complete line followed by a partial trailing line (no newline yet).
    const metaLine = `${JSON.stringify({ type: "event_msg", payload: { type: "noop" } })}\n`;
    const fullSecond = msgLine("m2", "complete-after-flush");
    const splitAt = Math.floor(fullSecond.length / 2);
    appendFileSync(file, metaLine + fullSecond.slice(0, splitAt));

    const mid = parseProjection(
      await historyProjection(file, undefined, boundary, "codex", "latest", "", true),
    );
    expect(mid.rows).toHaveLength(0);
    const expectedPos = Number(boundary.split(":")[2]) + Buffer.byteLength(metaLine);
    expect(Number(string(mid.page.end).split(":")[2])).toBe(expectedPos);

    // Finish writing the line and verify the next after read parses m2 completely.
    appendFileSync(file, fullSecond.slice(splitAt));
    const resumed = parseProjection(
      await historyProjection(file, undefined, string(mid.page.end), "codex", "latest", "", true),
    );
    expect(resumed.rows).toHaveLength(1);
    expect(optionalObject(resumed.rows[0]?.payload).id).toBe("m2");
  });

  test("B-C3: workspaceSampler isolates Herdr terminal failures so history notices still advance", async () => {
    const thread = crypto.randomUUID();
    const harnessDir = join(process.env.KITE_HARNESS_STATE_DIR as string, thread);
    mkdirSync(harnessDir, { recursive: true });
    writeFileSync(join(harnessDir, "history.jsonl"), msgLine("m1", "hello"));
    writeFileSync(
      join(harnessDir, "state.json"),
      JSON.stringify({ protocol: 2, status: "done", revision: 1, turn_id: "t1" }),
    );
    const sessionId = "a".repeat(32);
    const catalog: Catalog = {
      version: 1,
      revision: 1,
      sessions: [
        {
          id: sessionId,
          provider: "antigravity",
          title: "Test",
          reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
        },
      ],
    };
    // Point terminalPath to a nonexistent Herdr binary so agent.list fails.
    const sample = workspaceSampler(join(root, "missing-herdr-core"));
    const updates = await sample(catalog, { history: sessionId });
    const historyUpdate = updates.find((u) => u.workspace.topic === "history");
    expect(historyUpdate).toBeDefined();
    expect(optionalObject(historyUpdate?.workspace.value)[sessionId]).toBeDefined();
  });

  test("B-C4 & B-C7 & multi-block checkpoint: Owner caps live item/completed at 512 KiB, emits capped item/started on resume, and handles multi-block checkpoints", async () => {
    const thread = crypto.randomUUID();
    const dir = join(root, "owner-bc4");
    mkdirSync(dir, { recursive: true });
    atomic(join(dir, "session.json"), {
      id: "b".repeat(32),
      thread,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "",
      command: [process.execPath, "-e", ""],
      model: "",
    });
    const owner = new Owner(dir);
    owner["turn"] = "turn-1";

    const sockPath = join(dir, "owner.sock");
    const server = createServer((socket) => owner.attach(socket));
    await new Promise<void>((resolve) => server.listen(sockPath, resolve));
    const connectClient = async () => {
      const socket = createConnection(sockPath);
      await new Promise<void>((resolve, reject) => {
        socket.once("connect", resolve);
        socket.once("error", reject);
      });
      const received: ObjectValue[] = [];
      void (async () => {
        try {
          for await (const line of readLines(
            Readable.toWeb(socket) as ReadableStream<Uint8Array>,
            4 * 1024 * 1024,
          )) {
            received.push(object(parse(line)));
          }
        } catch {
          /* closed */
        }
      })();
      return {
        socket,
        received,
        send: (msg: ObjectValue) => socket.write(`${JSON.stringify(msg)}\n`),
      };
    };

    const clientA = await connectClient();
    const clientB = await connectClient();
    try {
      // Stream > 512 KiB text.
      const bigText = "字".repeat(200_000); // 600,000 bytes UTF-8 (> 512 KiB)
      owner["event"]({
        type: "assistant/message",
        seq: "big-1",
        data: { message: { content: [{ type: "text", text: bigText }] }, delta: bigText },
      });
      await Bun.sleep(20);

      // B-C7: mid-stream thread/resume over 512 KiB MUST emit item/started with capped: true.
      clientB.received.length = 0;
      clientB.send({ id: "res1", method: "thread/resume", params: { threadId: thread } });
      for (let i = 0; i < 50 && !clientB.received.some((m) => m.id === "res1"); i++)
        await Bun.sleep(10);
      const resumeStarted = clientB.received.find((m) => m.method === "item/started");
      expect(resumeStarted).toBeDefined();
      expect(optionalObject(optionalObject(resumeStarted?.params).item)).toMatchObject({
        type: "agentMessage",
        text: "",
        capped: true,
      });

      // Multi-text-block checkpoint slicing: append media + new text block on same ID.
      const multiId = "multi-1";
      owner["event"]({
        type: "assistant/message",
        seq: multiId,
        data: {
          message: { content: [{ type: "text", text: "first block long text" }] },
          delta: "first block long text",
        },
      });
      owner["checkpoint"]();
      owner["event"]({
        type: "assistant/message",
        seq: multiId,
        data: {
          message: {
            content: [
              { type: "text", text: "first block long text" },
              { type: "resource", resource: { text: "attachment" } },
              { type: "text", text: "short" },
            ],
          },
          delta: "short",
        },
      });
      owner["checkpoint"]();
      const historyLines = readFileSync(join(dir, "history.jsonl"), "utf8")
        .trim()
        .split("\n")
        .map((line) => object(parse(line)));
      const lastStream = historyLines.at(-1);
      expect(lastStream?.type).toBe("kite_stream");
      // Must NOT slice "short" with savedChars=21 (which would yield "").
      expect(optionalObject(lastStream?.payload).text).toBe("short");

      // B-C4: check live item/completed for big-1 was capped <= 512 KiB with truncated: true,
      // while history.jsonl retains the full 600 KB text.
      const findBigCompleted = () =>
        clientA.received.find(
          (m) =>
            m.method === "item/completed" &&
            optionalString(optionalObject(optionalObject(m.params).item).id).endsWith(":big-1"),
        );
      for (let i = 0; i < 50 && !findBigCompleted(); i++) await Bun.sleep(10);
      const bigCompleted = findBigCompleted();
      expect(bigCompleted).toBeDefined();
      const bigItem = optionalObject(optionalObject(bigCompleted?.params).item);
      expect(bigItem.truncated).toBe(true);
      expect(Buffer.byteLength(optionalString(bigItem.text), "utf8")).toBeLessThanOrEqual(
        512 * 1024,
      );
      expect(readFileSync(join(dir, "history.jsonl"), "utf8")).toContain(bigText);
    } finally {
      clientA.socket.destroy();
      clientB.socket.destroy();
      server.close();
      owner.close();
    }
  });

  test("B-C6: orphaned non-EOF kite_stream run is folded in both historyProjection and historyRows", async () => {
    const file = join(root, "orphan.jsonl");
    const rows = [
      { type: "event_msg", payload: { type: "task_started", turn_id: "t1" } },
      { type: "kite_stream", id: "orphan-1", payload: { prefix: [], text: "Hello " } },
      { type: "kite_stream", id: "orphan-1", payload: { text: "world!" } },
      // Crash/abort without a final response_item for orphan-1!
      { type: "event_msg", payload: { type: "task_aborted", turn_id: "t1", failed: false } },
    ];
    const lines = rows.map((r) => JSON.stringify(r));
    writeFileSync(file, `${lines.join("\n")}\n`);

    const folded = historyRows(lines, true);
    const orphanMsg = folded.find((r) => r.type === "response_item" && r.id === "orphan-1");
    expect(orphanMsg).toBeDefined();
    expect(JSON.stringify(orphanMsg)).toContain("Hello world!");

    const proj = parseProjection(await historyProjection(file));
    const projectedOrphan = proj.rows.find((r) => r.id === "orphan-1");
    expect(projectedOrphan).toBeDefined();
    expect(JSON.stringify(projectedOrphan)).toContain("Hello world!");
  });

  test("B-C8 & B-C9: displayLine handles non-payload image keywords safely; oversized Claude rows error visibly & strip thinking/base64", async () => {
    // B-C8: Claude tool_use containing "image_generation_call" inside first 1024 B has no record.payload.
    const safeFile = join(root, "claude-image-keyword.jsonl");
    writeFileSync(
      safeFile,
      `${JSON.stringify({
        type: "assistant",
        uuid: "u1",
        message: {
          role: "assistant",
          content: [
            {
              type: "tool_use",
              id: "call1",
              name: "Grep",
              input: { pattern: "image_generation_call", path: "packages/providers" },
            },
          ],
        },
      })}\n`,
    );
    const safeProj = parseProjection(
      await historyProjection(safeFile, undefined, undefined, "claude", "latest", "", true),
    );
    expect(safeProj.rows).toHaveLength(1);
    expect(safeProj.rows[0]?.uuid).toBe("u1");

    // B-C9: Claude private thinking block stripped so row stays under transport limit.
    const thinkingFile = join(root, "claude-thinking.jsonl");
    writeFileSync(
      thinkingFile,
      `${JSON.stringify({
        type: "assistant",
        uuid: "u2",
        message: {
          role: "assistant",
          content: [
            { type: "thinking", thinking: "t".repeat(5 * 1024 * 1024), signature: "sig" },
            { type: "text", text: "concise answer" },
          ],
        },
      })}\n`,
    );
    const thinkingProj = parseProjection(
      await historyProjection(thinkingFile, undefined, undefined, "claude", "latest", "", true),
    );
    expect(thinkingProj.rows).toHaveLength(1);
    expect(JSON.stringify(thinkingProj.rows[0])).toContain("concise answer");
    expect(JSON.stringify(thinkingProj.rows[0])).not.toContain('"thinking"');

    // B-C9: Oversized Claude display text row (> 4 MiB) errors visibly instead of silent skip.
    const hugeFile = join(root, "claude-huge.jsonl");
    writeFileSync(
      hugeFile,
      `${JSON.stringify({
        type: "assistant",
        uuid: "u3",
        message: {
          role: "assistant",
          content: [{ type: "text", text: "x".repeat(5 * 1024 * 1024) }],
        },
      })}\n`,
    );
    await expect(
      historyProjection(hugeFile, undefined, undefined, "claude", "latest", "", true),
    ).rejects.toThrow("conversation record exceeds the history transport limit");

    // B-C9: sourceLine strips Claude inline base64 image data on >limit fallback.
    const base64File = join(root, "claude-b64.jsonl");
    writeFileSync(
      base64File,
      `${JSON.stringify({
        type: "user",
        message: {
          content: [
            {
              type: "image",
              source: { type: "base64", media_type: "image/png", data: "A".repeat(200_000) },
            },
            { type: "text", text: "caption" },
          ],
        },
      })}\n`,
    );
    const fd = Bun.file(base64File);
    expect(fd.size).toBeGreaterThan(200_000);
    const { openSync, closeSync } = await import("node:fs");
    const handle = openSync(base64File, "r");
    try {
      const stripped = sourceLine(handle, 0, 4096, false);
      expect(stripped.text).not.toBeNull();
      expect(stripped.text).toContain('"data":""');
      expect(stripped.text).toContain("caption");
    } finally {
      closeSync(handle);
    }
  });

  test("B-C10: resolveHistorySource prefers active Codex & cwd-matching Claude over duplicates", async () => {
    const thread = "32345678-1234-1234-1234-123456789abc";
    const activeDir = join(root, ".codex/sessions/2026/12/30");
    const archivedDir = join(root, ".codex/archived_sessions");
    mkdirSync(activeDir, { recursive: true });
    mkdirSync(archivedDir, { recursive: true });
    const activeFile = join(activeDir, `rollout-2026-12-30-${thread}.jsonl`);
    const archivedFile = join(archivedDir, `rollout-2026-12-30-${thread}.jsonl`);
    writeFileSync(activeFile, msgLine("a", "active"));
    writeFileSync(archivedFile, msgLine("b", "archived"));
    const codexResolved = await resolveHistorySource({
      provider: "codex",
      kind: "id",
      value: thread,
    });
    expect(
      codexResolved?.file.endsWith(`sessions/2026/12/30/rollout-2026-12-30-${thread}.jsonl`),
    ).toBe(true);

    const cwd = join(root, "my-repo");
    mkdirSync(cwd, { recursive: true });
    const slug = cwd.replace(/[^A-Za-z0-9-]/g, "-");
    const cwdDir = join(root, ".claude/projects", slug);
    const otherDir = join(root, ".claude/projects/other-repo");
    mkdirSync(cwdDir, { recursive: true });
    mkdirSync(otherDir, { recursive: true });
    writeFileSync(join(cwdDir, "dup-session.jsonl"), '{"type":"user"}\n');
    writeFileSync(join(otherDir, "dup-session.jsonl"), '{"type":"user"}\n');
    const claudeResolved = await resolveHistorySource({
      provider: "claude",
      kind: "id",
      value: "dup-session",
      cwd,
    });
    expect(claudeResolved?.file).toContain(slug);

    // B-7: without cwd, ambiguous Claude duplicates MUST fail closed (never pick by mtime).
    await expect(
      resolveHistorySource({
        provider: "claude",
        kind: "id",
        value: "dup-session",
      }),
    ).rejects.toThrow("ambiguous history source");
  });

  test("B-C14 & Issue 3: native-history uses strict < on equal turn ordinal and keeps Codex commandActions & fileChange paths", async () => {
    const thread = "42345678-1234-1234-1234-123456789abc";
    mkdirSync(join(root, ".codex"), { recursive: true });
    const db = new Database(join(root, ".codex/thread_history_1.sqlite"));
    try {
      db.exec(
        "CREATE TABLE thread_items(thread_id TEXT,item_id TEXT,item_type TEXT,item_json TEXT,rollout_ordinal INTEGER,updated_at_ordinal INTEGER,created_at_ms INTEGER); CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,status TEXT,error_json TEXT,rollout_ordinal INTEGER,rollout_end_ordinal INTEGER)",
      );
      db.query("INSERT INTO thread_items VALUES(?,?,?,?,?,?,?)").run(
        thread,
        "cmd-1",
        "commandExecution",
        JSON.stringify({
          id: "cmd-1",
          type: "commandExecution",
          command: "cargo test -p kite-app",
          cwd: "/repo",
          commandActions: [{ type: "test", command: "cargo test -p kite-app" }],
          status: "completed",
          aggregatedOutput: "ok",
          exitCode: 0,
        }),
        1,
        1,
        1,
      );
      db.query("INSERT INTO thread_items VALUES(?,?,?,?,?,?,?)").run(
        thread,
        "a-1",
        "agentMessage",
        JSON.stringify({ id: "a-1", type: "agentMessage", text: "done", phase: "final_answer" }),
        2,
        2,
        2,
      );
      const file = (await nativeHistoryFile(thread)) as string;
      const beforeIno = statSync(file).ino;
      // Turn completes with rollout_end_ordinal EQUAL to last item's rollout_ordinal (2).
      db.query("INSERT INTO thread_turns VALUES(?,?,?,?,?,?)").run(
        thread,
        "turn-1",
        "completed",
        null,
        1,
        2,
      );
      await nativeHistoryFile(thread);
      expect(statSync(file).ino).toBe(beforeIno);
      const content = readFileSync(file, "utf8");
      expect(content).toContain("commandActions");

      // fileChange preserves changes array with paths.
      const fcRows = nativeRecords({
        id: "fc-1",
        type: "fileChange",
        status: "completed",
        changes: [{ path: "crates/kite-agent/src/lib.rs", kind: "update", diff: "+a\n-b" }],
      });
      expect(JSON.stringify(fcRows[0])).toContain("crates/kite-agent/src/lib.rs");
    } finally {
      db.close();
    }
  });

  test("B-C5 & Issue 3: AcpAdapter and Dsh split assistant messages at tools, separate raw id from title, and emit tool/update refinements", () => {
    class TestAcp extends AcpAdapter {
      async run(): Promise<undefined> {
        return undefined;
      }
      seedSession(id: string) {
        this.session = id;
        this["active"] = { ids: new Set([1]), done: Promise.withResolvers<void>() };
        this["startMessage"]();
      }
      injectUpdate(update: ObjectValue) {
        this["update"]({
          method: "session/update",
          params: { sessionId: this.session, update },
        });
      }
    }

    const acpEvents: ObjectValue[] = [];
    const adapter = new TestAcp(
      {
        command: [process.execPath, "-e", ""],
        cwd: root,
        model: "",
        route: "",
        event: (e) => acpEvents.push(e),
        permission: () => {},
        persist: () => {},
      },
      null,
    );
    try {
      adapter.seedSession("s1");
      adapter.injectUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "Before tool" },
      });
      adapter.injectUpdate({
        sessionUpdate: "tool_call",
        toolCallId: "tc1",
        title: "Edit README.md",
        kind: "edit",
        locations: [{ path: "README.md", line: 10 }],
        rawInput: { Path: "README.md" },
      });
      adapter.injectUpdate({
        sessionUpdate: "tool_call_update",
        toolCallId: "tc1",
        title: "Update README.md badges",
        kind: "edit",
        locations: [{ path: "README.md", line: 12 }],
        rawInput: { toolSummary: "Update README badges" },
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: "updated" } }],
      });
      adapter.injectUpdate({
        sessionUpdate: "agent_message_chunk",
        content: { type: "text", text: "After tool" },
      });

      const msgs = acpEvents.filter((e) => e.type === "assistant/message");
      expect(msgs).toHaveLength(2);
      expect(msgs[0]?.seq).not.toBe(msgs[1]?.seq);

      const call = acpEvents.find((e) => e.type === "tool/call");
      expect(optionalObject(call?.data)).toMatchObject({
        callId: "tc1",
        name: "edit",
        title: "Edit README.md",
        kind: "edit",
        locations: [{ path: "README.md", line: 10 }],
      });

      const update = acpEvents.find((e) => e.type === "tool/update");
      expect(optionalObject(update?.data)).toMatchObject({
        callId: "tc1",
        title: "Update README.md badges",
        kind: "edit",
        locations: [{ path: "README.md", line: 12 }],
      });
      expect(optionalString(optionalObject(update?.data).arguments)).toContain("README.md");
      expect(optionalString(optionalObject(update?.data).arguments)).toContain(
        "Update README badges",
      );
    } finally {
      adapter.close();
    }

    // Dsh rotates message ID on tool_call without messageId and emits tool/update.
    const dshEvents: ObjectValue[] = [];
    const dsh = new Dsh({
      command: [process.execPath, "-e", ""],
      cwd: root,
      model: "",
      route: "",
      event: (e) => dshEvents.push(e),
      permission: () => {},
      persist: () => {},
    });
    try {
      dsh["session"] = "d1";
      dsh["message"] = "msg-initial";
      dsh["update"]({
        method: "session/update",
        params: {
          sessionId: "d1",
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Pre" } },
        },
      });
      dsh["update"]({
        method: "session/update",
        params: {
          sessionId: "d1",
          update: {
            sessionUpdate: "tool_call",
            toolCallId: "t1",
            title: "Read Cargo.toml",
            kind: "read",
            locations: [{ path: "Cargo.toml" }],
            rawInput: { path: "Cargo.toml" },
          },
        },
      });
      dsh["update"]({
        method: "session/update",
        params: {
          sessionId: "d1",
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Post" } },
        },
      });
      const dshMsgs = dshEvents.filter((e) => e.type === "assistant/message");
      expect(dshMsgs).toHaveLength(2);
      expect(dshMsgs[0]?.seq).not.toBe(dshMsgs[1]?.seq);
      const dshCall = dshEvents.find((e) => e.type === "tool/call");
      expect(optionalObject(dshCall?.data)).toMatchObject({
        name: "read",
        title: "Read Cargo.toml",
        kind: "read",
        locations: [{ path: "Cargo.toml" }],
      });
    } finally {
      dsh.close();
    }
  });

  test("B-C16: AcpControl coalesces >32 early events without dropping lifecycle, preserves accumulated text on empty/content item/completed, and acp-history preserves multi-segment replies", () => {
    const control = new AcpControl(
      { workspaces: [root], terminalPath: "none", machine: "test", defaultProvider: "codex" },
      {
        list: async () => [],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    const turn = {
      record: { id: "c".repeat(32), provider: "codex", title: "test" },
      messages: new Map<string, string>(),
      tools: new Map<string, ObjectValue>(),
      pending: new Map(),
      followUps: [],
      seenForms: new Set<string>(),
      early: [] as ObjectValue[],
      truncated: false,
      updatedAt: new Date().toISOString(),
    };

    // Buffer 50 early deltas + item/completed + turn/completed before turn.id is assigned.
    for (let i = 0; i < 50; i++) {
      control["event"](turn as never, {
        method: "item/agentMessage/delta",
        params: { threadId: "t1", turnId: "turn-1", itemId: "m1", delta: `d${i}-` },
      });
    }
    control["event"](turn as never, {
      method: "item/completed",
      params: { threadId: "t1", turnId: "turn-1", item: { id: "m1", type: "agentMessage" } },
    });
    control["event"](turn as never, {
      method: "turn/completed",
      params: { threadId: "t1", turn: { id: "turn-1", status: "completed" } },
    });

    const early = turn.early as ObjectValue[];
    // 50 deltas coalesced into 1 + item/completed + turn/completed = 3 entries, zero dropped!
    expect(early).toHaveLength(3);
    expect(early[0]?.method).toBe("item/agentMessage/delta");
    expect(early[1]?.method).toBe("item/completed");
    expect(early[2]?.method).toBe("turn/completed");
    expect(turn.truncated).toBe(false);

    // Project: empty item/completed must NOT erase accumulated delta text.
    control["project"](turn as never, "m1", {}, "item/agentMessage/delta", "Accumulated text");
    control["project"](
      turn as never,
      "m1",
      { id: "m1", type: "agentMessage" },
      "item/completed",
      "",
    );
    expect(turn.messages.get("m1")).toBe("Accumulated text");

    // Project: item.content-only item/completed is read properly.
    control["project"](
      turn as never,
      "m2",
      { id: "m2", type: "agentMessage", content: [{ type: "text", text: "Content block reply" }] },
      "item/completed",
      "",
    );
    expect(turn.messages.get("m2")).toBe("Content block reply");

    // acp-history preserves pre-tool + post-tool segments even when last_agent_message is set.
    const thread = crypto.randomUUID();
    const hDir = join(process.env.KITE_HARNESS_STATE_DIR as string, thread);
    mkdirSync(hDir, { recursive: true });
    writeFileSync(
      join(hDir, "history.jsonl"),
      `${[
        { type: "event_msg", payload: { type: "task_started", turn_id: "t-multi" } },
        {
          id: "seg1",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Pre-tool summary" }],
          },
        },
        {
          id: "seg2",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Final answer" }],
          },
        },
        {
          type: "event_msg",
          payload: {
            type: "task_complete",
            turn_id: "t-multi",
            last_agent_message: "Final answer",
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const recovered = historyTurn({
      id: "d".repeat(32),
      provider: "antigravity",
      title: "",
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
    });
    expect(recovered?.reply).toBe("Pre-tool summary\n\nFinal answer");
  });

  test("B-C17: Pi tracks streamedText per contentIndex and projects non-text blocks in message_end", async () => {
    const events: ObjectValue[] = [];
    const pi = new Pi({
      command: [process.execPath, "-e", ""],
      cwd: root,
      model: "",
      route: "",
      event: (e) => events.push(e),
      permission: () => {},
      persist: () => {},
    });
    try {
      const activeTurn = { done: Promise.withResolvers<void>() };
      activeTurn.done.promise.catch(() => {});
      pi["active"] = activeTurn;
      pi["startMessage"]();
      // Block 0 streams via text_delta; block 1 arrives only via text_end!
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "Block0 " },
      });
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_end", contentIndex: 1, content: "Block1" },
      });
      // message_end carries both text blocks PLUS an image block.
      pi["handleEvent"]({
        type: "message_end",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [
            { type: "text", text: "Block0 " },
            { type: "text", text: "Block1" },
            { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
          ],
        },
      });
      const assistantEvents = events.filter((e) => e.type === "assistant/message");
      const allDeltas = assistantEvents
        .map((e) => optionalString(optionalObject(e.data).delta))
        .join("");
      expect(allDeltas).toBe("Block0 \nBlock1");
      const finalContent = array(
        optionalObject(optionalObject(assistantEvents.at(-1)?.data).message).content,
      );
      expect(finalContent.some((b) => optionalObject(b).type === "image")).toBe(true);

      // B-8: sparse delta (only index 1 streamed) MUST emit a full-snapshot correction
      // WITHOUT delta="A" (which would append after "B" to produce "BA" in live clients).
      events.length = 0;
      pi["startMessage"]();
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_delta", contentIndex: 1, delta: "B" },
      });
      pi["handleEvent"]({
        type: "message_end",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [
            { type: "text", text: "A" },
            { type: "text", text: "B" },
          ],
        },
      });
      const sparseEvent = events.at(-1);
      expect(optionalObject(sparseEvent?.data).delta).toBeUndefined();
      const sparseFinal = array(optionalObject(optionalObject(sparseEvent?.data).message).content);
      expect(sparseFinal).toEqual([
        { type: "text", text: "A" },
        { type: "text", text: "B" },
      ]);

      // Partial delta reconciliation ("Hel" -> "Hello" is a strict append-prefix -> delta="lo").
      events.length = 0;
      pi["startMessage"]();
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "Hel" },
      });
      pi["handleEvent"]({
        type: "message_end",
        message: {
          role: "assistant",
          stopReason: "stop",
          content: [{ type: "text", text: "Hello" }],
        },
      });
      const partialEvent = events.at(-1);
      expect(optionalObject(partialEvent?.data).delta).toBe("lo");
      const partialFinal = array(
        optionalObject(optionalObject(partialEvent?.data).message).content,
      );
      expect(partialFinal).toEqual([{ type: "text", text: "Hello" }]);

      // Non-tail text_end edit MUST emit full snapshot without delta.
      events.length = 0;
      pi["startMessage"]();
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "first" },
      });
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_delta", contentIndex: 1, delta: "second" },
      });
      pi["handleEvent"]({
        type: "message_update",
        assistantMessageEvent: { type: "text_end", contentIndex: 0, content: "FIRST" },
      });
      const nonTailEvent = events.at(-1);
      expect(optionalObject(nonTailEvent?.data).delta).toBeUndefined();
      expect(optionalObject(nonTailEvent?.data).replace).toBe(true);
      expect(array(optionalObject(optionalObject(nonTailEvent?.data).message).content)).toEqual([
        { type: "text", text: "FIRST" },
        { type: "text", text: "second" },
      ]);

      // B-8 Round 3 repro: end-to-end Pi -> Owner live events emit cross-block `\n`
      // separator, use in-progress replacement (NO premature item/completed), write
      // response_item ONCE, and emit item/completed ONCE on flush.
      const b8Dir = join(root, "owner-b8");
      mkdirSync(b8Dir, { recursive: true });
      atomic(join(b8Dir, "session.json"), {
        id: "1".repeat(32),
        thread: crypto.randomUUID(),
        provider: "pi",
        route: "",
        cwd: root,
        title: "",
        command: [process.execPath, "-e", ""],
        model: "",
      });
      const b8Owner = new Owner(b8Dir);
      try {
        const notifs: ObjectValue[] = [];
        const responseItems: ObjectValue[] = [];
        b8Owner["notify"] = (method: string, params: ObjectValue) => {
          notifs.push({ method, params });
        };
        b8Owner["writeRecordDirect"] = (
          id: string,
          payload: ObjectValue,
          type = "response_item",
        ) => {
          if (type === "response_item") responseItems.push({ id, payload });
        };
        b8Owner["turn"] = "turn-b8";
        const b8Pi = new Pi({
          command: [process.execPath, "-e", ""],
          cwd: root,
          model: "",
          route: "",
          event: (e) => b8Owner["event"](e),
          permission: () => {},
          persist: () => {},
        });
        try {
          const t = { done: Promise.withResolvers<void>() };
          t.done.promise.catch(() => {});
          b8Pi["active"] = t;
          b8Pi["startMessage"]();
          // [first] -> [first, second] -> [FIRST, second] -> [FIRST, second!] -> flush
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "first" },
          });
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_delta", contentIndex: 1, delta: "second" },
          });
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_end", contentIndex: 0, content: "FIRST" },
          });
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_delta", contentIndex: 1, delta: "!" },
          });
          b8Owner["flushStream"]();

          const deltas = notifs
            .filter((n) => n.method === "item/agentMessage/delta")
            .map((n) => optionalString(optionalObject(n.params).delta));
          expect(deltas).toEqual(["first", "\nsecond", "!"]);
          const completed = notifs.filter((n) => n.method === "item/completed");
          expect(completed).toHaveLength(1);
          expect(
            optionalString(optionalObject(optionalObject(completed[0]?.params).item).text),
          ).toBe("FIRST\nsecond!");
          expect(responseItems).toHaveLength(1);
          const replacedStarts = notifs.filter(
            (n) =>
              n.method === "item/started" &&
              optionalObject(optionalObject(n.params).item).replace === true,
          );
          expect(replacedStarts).toHaveLength(1);
          expect(
            optionalString(optionalObject(optionalObject(replacedStarts[0]?.params).item).text),
          ).toBe("FIRST\nsecond");

          // B-8 Round 4 repro: shorter mid-stream replacement (first -> FIX -> FIX! -> flush)
          // MUST emit explicit item.replace: true so Rust replaces unconditionally (never first!).
          notifs.length = 0;
          responseItems.length = 0;
          b8Pi["startMessage"]();
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "first" },
          });
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_end", contentIndex: 0, content: "FIX" },
          });
          b8Pi["handleEvent"]({
            type: "message_update",
            assistantMessageEvent: { type: "text_delta", contentIndex: 0, delta: "!" },
          });
          expect(notifs.filter((n) => n.method === "item/completed")).toHaveLength(0);
          expect(responseItems).toHaveLength(0);
          const shortReplace = notifs.filter(
            (n) =>
              n.method === "item/started" &&
              optionalObject(optionalObject(n.params).item).replace === true,
          );
          expect(shortReplace).toHaveLength(1);
          expect(
            optionalString(optionalObject(optionalObject(shortReplace[0]?.params).item).text),
          ).toBe("FIX");
          b8Owner["flushStream"]();
          expect(
            notifs
              .filter((n) => n.method === "item/agentMessage/delta")
              .map((n) => optionalString(optionalObject(n.params).delta)),
          ).toEqual(["first", "!"]);
          expect(notifs.filter((n) => n.method === "item/completed")).toHaveLength(1);
          expect(responseItems).toHaveLength(1);

          // B-8 Round 5: thread/resume preserves replace:true before checkpoint when uncapped,
          // and clears/omits replace:true once capped > 512 KiB (mutually exclusive with capped:true).
          const clientEvents: ObjectValue[] = [];
          const fakeSocket = {
            destroyed: false,
            writableEnded: false,
            write: (line: string) => {
              clientEvents.push(object(parse(line)));
              return true;
            },
          } as unknown as import("node:net").Socket;

          // (a) Uncapped replace -> thread/resume emits replace:true without capped.
          notifs.length = 0;
          clientEvents.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "resume-replace-1",
            data: { message: { content: [{ type: "text", text: "first" }] }, delta: "first" },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "resume-replace-1",
            data: { message: { content: [{ type: "text", text: "FIX" }] }, replace: true },
          });
          expect(b8Owner["stream"]?.replaced).toBe(true);
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const resumedReplace = clientEvents.find((e) => e.method === "item/started");
          expect(optionalObject(optionalObject(resumedReplace?.params).item)).toMatchObject({
            type: "agentMessage",
            text: "FIX",
            replace: true,
          });
          expect(
            optionalObject(optionalObject(resumedReplace?.params).item).capped,
          ).toBeUndefined();

          // (b) Appending > 512 KiB after replace clears replaced so thread/resume emits capped:true ONLY.
          const overCap = `${"x".repeat(524_289)}`;
          clientEvents.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "resume-replace-1",
            data: { message: { content: [{ type: "text", text: overCap }] }, delta: overCap },
          });
          expect(b8Owner["stream"]?.replaced).toBe(false);
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const resumedCapped = clientEvents.find((e) => e.method === "item/started");
          expect(optionalObject(optionalObject(resumedCapped?.params).item).capped).toBe(true);
          expect(
            optionalObject(optionalObject(resumedCapped?.params).item).replace,
          ).toBeUndefined();

          // (c) Direct replaceStreamMessage > 512 KiB emits capped:true WITHOUT replace:true.
          notifs.length = 0;
          clientEvents.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "resume-replace-cap",
            data: { message: { content: [{ type: "text", text: overCap }] }, replace: true },
          });
          const directCapped = notifs.find(
            (n) =>
              n.method === "item/started" &&
              optionalString(optionalObject(optionalObject(n.params).item).id).endsWith(
                ":resume-replace-cap",
              ),
          );
          expect(optionalObject(optionalObject(directCapped?.params).item).capped).toBe(true);
          expect(optionalObject(optionalObject(directCapped?.params).item).replace).toBeUndefined();
          expect(b8Owner["stream"]?.replaced).toBe(false);
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const directResume = clientEvents.find((e) => e.method === "item/started");
          expect(optionalObject(optionalObject(directResume?.params).item).capped).toBe(true);
          expect(optionalObject(optionalObject(directResume?.params).item).replace).toBeUndefined();
          b8Owner["flushStream"]();

          // Round 7 B-5/B-8: verify strictly monotonic (streamRevision, streamFinal)
          // across live started -> delta -> checkpoint -> replace -> resume -> final completed/response_item.
          const verNotifs: ObjectValue[] = [];
          const verRecords: Array<{ id: string; type: string; payload: ObjectValue }> = [];
          const verResume: ObjectValue[] = [];
          const verSocket = {
            destroyed: false,
            writableEnded: false,
            write: (line: string) => {
              verResume.push(object(parse(line)));
              return true;
            },
          } as unknown as import("node:net").Socket;
          b8Owner["notify"] = (method: string, params: ObjectValue) => {
            verNotifs.push({ method, params });
          };
          b8Owner["writeRecordDirect"] = (
            id: string,
            payload: ObjectValue,
            type = "response_item",
          ) => {
            verRecords.push({ id, type, payload });
          };
          b8Owner["event"]({
            type: "assistant/message",
            seq: "ver-1",
            data: { message: { content: [{ type: "text", text: "first" }] }, delta: "first" },
          });
          b8Owner["checkpoint"]();
          b8Owner["event"]({
            type: "assistant/message",
            seq: "ver-1",
            data: { message: { content: [{ type: "text", text: "fir" }] }, replace: true },
          });
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            verSocket,
          );
          b8Owner["flushStream"]();

          const liveStart = verNotifs.find((n) => n.method === "item/started");
          const liveDelta = verNotifs.find((n) => n.method === "item/agentMessage/delta");
          const liveReplace = verNotifs.filter((n) => n.method === "item/started").at(-1);
          const resumedVer = verResume.find((n) => n.method === "item/started");
          const liveDone = verNotifs.find((n) => n.method === "item/completed");
          const ckptRec = verRecords.find((r) => r.type === "kite_stream");
          const finalRec = verRecords.find((r) => r.type === "response_item");

          const revStart = Number(
            optionalObject(optionalObject(liveStart?.params).item).streamRevision,
          );
          const revDelta = Number(optionalObject(liveDelta?.params).streamRevision);
          const revCkpt = Number(ckptRec?.payload._kite_stream_revision);
          const revReplace = Number(
            optionalObject(optionalObject(liveReplace?.params).item).streamRevision,
          );
          const revResume = Number(
            optionalObject(optionalObject(resumedVer?.params).item).streamRevision,
          );
          const revDone = Number(
            optionalObject(optionalObject(liveDone?.params).item).streamRevision,
          );
          const revFinalRec = Number(finalRec?.payload._kite_stream_revision);

          expect(revStart).toBe(1);
          expect(revDelta).toBe(1);
          expect(revCkpt).toBe(1);
          expect(revReplace).toBeGreaterThan(revCkpt);
          expect(revResume).toBe(revReplace);
          expect(revDone).toBeGreaterThan(revReplace);
          expect(revFinalRec).toBe(revDone);

          expect(optionalObject(optionalObject(liveStart?.params).item).streamFinal).toBe(false);
          expect(optionalObject(liveDelta?.params).streamFinal).toBe(false);
          expect(ckptRec?.payload._kite_stream_final).toBe(false);
          expect(ckptRec?.payload._kite_stream_raw_bytes).toBe(Buffer.byteLength("first", "utf8"));
          expect(ckptRec?.payload._kite_stream_raw_sha256).toMatch(/^[0-9a-f]{64}$/);
          expect(optionalObject(optionalObject(liveReplace?.params).item).streamFinal).toBe(false);
          expect(optionalObject(optionalObject(resumedVer?.params).item).streamFinal).toBe(false);
          expect(optionalObject(optionalObject(liveDone?.params).item).streamFinal).toBe(true);
          expect(finalRec?.payload._kite_stream_final).toBe(true);

          // Verify managed-history folds checkpoint revision, stream_final=false, and exact raw boundary.
          const folded = historyRows(
            [
              JSON.stringify({
                type: "kite_stream",
                id: "fold-ver-1",
                payload: {
                  prefix: [],
                  text: "hel",
                  _kite_stream_revision: 3,
                  _kite_stream_final: false,
                  _kite_stream_raw_bytes: 3,
                  _kite_stream_raw_sha256: "a".repeat(64),
                },
              }),
              JSON.stringify({
                type: "kite_stream",
                id: "fold-ver-1",
                payload: {
                  text: "lo",
                  _kite_stream_revision: 5,
                  _kite_stream_final: false,
                  _kite_stream_raw_bytes: 5,
                  _kite_stream_raw_sha256: "b".repeat(64),
                },
              }),
            ],
            true,
          );
          expect(folded).toHaveLength(1);
          expect(optionalObject(folded[0]?.payload)._kite_stream_revision).toBe(5);
          expect(optionalObject(folded[0]?.payload)._kite_stream_final).toBe(false);
          expect(optionalObject(folded[0]?.payload)._kite_stream_raw_bytes).toBe(5);
          expect(optionalObject(folded[0]?.payload)._kite_stream_raw_sha256).toBe("b".repeat(64));

          // Round 12 B-8 repros: _kite_stream_raw_bytes / _kite_stream_raw_sha256 MUST match
          // the exact live-emitted delta bytes (matching Rust s.text byte-for-byte), not
          // post-projection text or "\n"-joined blocks when ACP/DSH emit empty media deltas.
          const { createHash } = await import("node:crypto");
          const hexSha = (s: string) => createHash("sha256").update(s, "utf8").digest("hex");

          // Repro 1: ACP/DSH [Text("A"), Image, Text("B")] + delta "" / "B" / "C".
          const r12Records: Array<{ id: string; type: string; payload: ObjectValue }> = [];
          b8Owner["writeRecordDirect"] = (
            id: string,
            payload: ObjectValue,
            type = "response_item",
          ) => {
            r12Records.push({ id, type, payload });
          };
          const pngBlock = { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" };
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r12-acp",
            data: { message: { content: [{ type: "text", text: "A" }] }, delta: "A" },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r12-acp",
            data: { message: { content: [{ type: "text", text: "A" }, pngBlock] }, delta: "" },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r12-acp",
            data: {
              message: {
                content: [{ type: "text", text: "A" }, pngBlock, { type: "text", text: "B" }],
              },
              delta: "B",
            },
          });
          b8Owner["checkpoint"]();
          const r12Ckpt = r12Records.filter((r) => r.type === "kite_stream").at(-1);
          expect(r12Ckpt?.payload._kite_stream_raw_bytes).toBe(2);
          expect(r12Ckpt?.payload._kite_stream_raw_sha256).toBe(hexSha("AB"));
          const r12Folded = historyRows(
            [JSON.stringify({ type: "kite_stream", id: r12Ckpt?.id, payload: r12Ckpt?.payload })],
            true,
          );
          expect(optionalObject(r12Folded[0]?.payload)._kite_stream_raw_bytes).toBe(2);
          expect(optionalObject(r12Folded[0]?.payload)._kite_stream_raw_sha256).toBe(hexSha("AB"));
          b8Owner["flushStream"]();

          // Repro 2: Mixed Markdown image + native image -> non-final direct response_item
          // stamped with pre-projection raw bytes & SHA-256, preserved verbatim by history.ts.
          r12Records.length = 0;
          const rawMd = "A![x](https://example.com/p.png)B";
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r12-mix",
            data: { message: { content: [{ type: "text", text: rawMd }] }, delta: rawMd },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r12-mix",
            data: { message: { content: [{ type: "text", text: rawMd }, pngBlock] }, delta: "" },
          });
          const r12Direct = r12Records.find((r) => r.type === "response_item");
          expect(r12Direct?.payload._kite_stream_final).toBe(false);
          expect(r12Direct?.payload._kite_stream_raw_bytes).toBe(Buffer.byteLength(rawMd, "utf8"));
          expect(r12Direct?.payload._kite_stream_raw_sha256).toBe(hexSha(rawMd));
          // Verify history.ts sourceLine/displayLine preserves the pre-stamped raw boundary.
          const histFile = join(root, "r12-mix.jsonl");
          writeFileSync(
            histFile,
            `${JSON.stringify({ id: r12Direct?.id, type: "response_item", payload: r12Direct?.payload })}\n`,
          );
          const proj = parseProjection(
            await historyProjection(histFile, undefined, undefined, "codex", "latest", "", true),
          );
          expect(optionalObject(proj.rows[0]?.payload)._kite_stream_raw_bytes).toBe(
            Buffer.byteLength(rawMd, "utf8"),
          );
          expect(optionalObject(proj.rows[0]?.payload)._kite_stream_raw_sha256).toBe(hexSha(rawMd));

          // Round 13 B-8 repro 1: Completion frames (flushStream normal, flushStream write-failure,
          // and assistantMessage) MUST reuse emittedTexts ("ABC") instead of "\n"-joining blocks
          // ("A\nBC") so pending.rs preserves native image attachments; genuine final rewrites
          // via assistantMessage still emit the rewritten text.
          const r13Notifs: ObjectValue[] = [];
          b8Owner["notify"] = (method: string, params: ObjectValue) => {
            r13Notifs.push({ method, params });
          };
          const r13Content = [{ type: "text", text: "A" }, pngBlock, { type: "text", text: "BC" }];
          const streamAcpAbc = (seq: string, checkpointAfterB = false) => {
            b8Owner["event"]({
              type: "assistant/message",
              seq,
              data: { message: { content: [{ type: "text", text: "A" }] }, delta: "A" },
            });
            b8Owner["event"]({
              type: "assistant/message",
              seq,
              data: { message: { content: [{ type: "text", text: "A" }, pngBlock] }, delta: "" },
            });
            b8Owner["event"]({
              type: "assistant/message",
              seq,
              data: {
                message: {
                  content: [{ type: "text", text: "A" }, pngBlock, { type: "text", text: "B" }],
                },
                delta: "B",
              },
            });
            if (checkpointAfterB) b8Owner["checkpoint"]();
            b8Owner["event"]({
              type: "assistant/message",
              seq,
              data: { message: { content: r13Content }, delta: "C" },
            });
          };

          // (1a) Normal flushStream (checkpoint at "AB", then "C", then flushStream)
          r13Notifs.length = 0;
          r12Records.length = 0;
          streamAcpAbc("r13-flush-ok", true);
          expect(
            r12Records.filter((r) => r.type === "kite_stream").at(-1)?.payload
              ._kite_stream_raw_sha256,
          ).toBe(hexSha("AB"));
          b8Owner["flushStream"]();
          const flushOkItem = optionalObject(
            optionalObject(r13Notifs.filter((n) => n.method === "item/completed").at(-1)?.params)
              .item,
          );
          expect(flushOkItem.text).toBe("ABC");
          expect(flushOkItem.streamFinal).toBe(true);

          // (1b) Write-failure flushStream(true)
          r13Notifs.length = 0;
          streamAcpAbc("r13-flush-fail");
          b8Owner["writeRecordDirect"] = () => {
            throw new Error("ENOSPC");
          };
          b8Owner["flushStream"](true);
          const flushFailItem = optionalObject(
            optionalObject(r13Notifs.filter((n) => n.method === "item/completed").at(-1)?.params)
              .item,
          );
          expect(flushFailItem.text).toBe("ABC");
          expect(flushFailItem.failed).toBe(true);
          // Reset persistence state for subsequent cases.
          b8Owner["unpersistedRecords"].length = 0;
          b8Owner["droppedRecord"] = false;
          b8Owner["persistenceError"] = undefined;
          b8Owner["writeRecordDirect"] = (
            id: string,
            payload: ObjectValue,
            type = "response_item",
          ) => {
            r12Records.push({ id, type, payload });
          };

          // (1c) Un-rewritten assistantMessage completion preserves "ABC"
          r13Notifs.length = 0;
          streamAcpAbc("r13-complete-same");
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-complete-same",
            data: { message: { content: r13Content } },
          });
          expect(
            optionalObject(
              optionalObject(r13Notifs.filter((n) => n.method === "item/completed").at(-1)?.params)
                .item,
            ).text,
          ).toBe("ABC");

          // (1d) Genuine rewrite via assistantMessage emits the rewritten text
          r13Notifs.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-rewrite",
            data: { message: { content: [{ type: "text", text: "first" }] }, delta: "first" },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-rewrite",
            data: { message: { content: [{ type: "text", text: "FIX" }] } },
          });
          expect(
            optionalObject(
              optionalObject(r13Notifs.filter((n) => n.method === "item/completed").at(-1)?.params)
                .item,
            ).text,
          ).toBe("FIX");

          // Round 13 B-8 repro 2: Same-ID oversized replaceStreamMessage ("old" -> >512 KiB)
          // MUST NOT replay stale "old" on thread/resume and MUST keep capped:true (without
          // replace:true) across subsequent deltas and checkpoints.
          r13Notifs.length = 0;
          clientEvents.length = 0;
          r12Records.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-same-id-cap",
            data: { message: { content: [{ type: "text", text: "old" }] }, delta: "old" },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-same-id-cap",
            data: { message: { content: [{ type: "text", text: overCap }] }, replace: true },
          });
          const sameIdStart = optionalObject(
            optionalObject(
              r13Notifs
                .filter(
                  (n) =>
                    n.method === "item/started" &&
                    optionalString(optionalObject(optionalObject(n.params).item).id).endsWith(
                      ":r13-same-id-cap",
                    ),
                )
                .at(-1)?.params,
            ).item,
          );
          expect(sameIdStart.capped).toBe(true);
          expect(sameIdStart.replace).toBeUndefined();
          expect(sameIdStart.text).toBe("");

          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const sameIdResume = optionalObject(
            optionalObject(clientEvents.find((e) => e.method === "item/started")?.params).item,
          );
          expect(sameIdResume.capped).toBe(true);
          expect(sameIdResume.replace).toBeUndefined();
          expect(sameIdResume.text).toBe("");

          // Subsequent delta appends to full corrected text (never stale "old" or "").
          clientEvents.length = 0;
          const overCapPlus = `${overCap}!`;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-same-id-cap",
            data: { message: { content: [{ type: "text", text: overCapPlus }] }, delta: "!" },
          });
          b8Owner["checkpoint"]();
          const sameIdCkpt = r12Records.filter((r) => r.type === "kite_stream").at(-1);
          expect(sameIdCkpt?.payload._kite_stream_raw_bytes).toBe(
            Buffer.byteLength(overCapPlus, "utf8"),
          );
          expect(sameIdCkpt?.payload._kite_stream_raw_sha256).toBe(hexSha(overCapPlus));
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const afterDeltaResume = optionalObject(
            optionalObject(clientEvents.find((e) => e.method === "item/started")?.params).item,
          );
          expect(afterDeltaResume.capped).toBe(true);
          expect(afterDeltaResume.replace).toBeUndefined();
          expect(afterDeltaResume.text).toBe("");
          b8Owner["flushStream"]();

          // First-time oversized replaceStreamMessage (no prior delta) followed by delta "!"
          // retains full 524,290 bytes (never restarts from "").
          clientEvents.length = 0;
          r12Records.length = 0;
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-first-cap",
            data: { message: { content: [{ type: "text", text: overCap }] }, replace: true },
          });
          b8Owner["event"]({
            type: "assistant/message",
            seq: "r13-first-cap",
            data: { message: { content: [{ type: "text", text: overCapPlus }] }, delta: "!" },
          });
          b8Owner["checkpoint"]();
          const firstCapCkpt = r12Records.filter((r) => r.type === "kite_stream").at(-1);
          expect(firstCapCkpt?.payload._kite_stream_raw_bytes).toBe(
            Buffer.byteLength(overCapPlus, "utf8"),
          );
          expect(firstCapCkpt?.payload._kite_stream_raw_sha256).toBe(hexSha(overCapPlus));
          await b8Owner["requestLocked"](
            "thread/resume",
            { threadId: b8Owner.info.thread },
            fakeSocket,
          );
          const firstCapResume = optionalObject(
            optionalObject(clientEvents.find((e) => e.method === "item/started")?.params).item,
          );
          expect(firstCapResume.capped).toBe(true);
          expect(firstCapResume.replace).toBeUndefined();
          expect(firstCapResume.text).toBe("");
          b8Owner["flushStream"]();
        } finally {
          b8Pi.close();
        }
      } finally {
        b8Owner.close();
      }
    } finally {
      pi.close();
    }
  });

  test("catalog-watch chunks oversized >4 MiB facts updates into <=4 MiB frames", () => {
    const bigFact = (i: number) => ({
      session_id: String(i).padStart(32, "0"),
      controls: "x".repeat(300_000),
    });
    const hugeUpdate = {
      workspace: {
        topic: "facts",
        value: {
          changed: Array.from({ length: 16 }, (_, i) => bigFact(i)),
          removed: ["f".repeat(32)],
        },
      },
    };
    const frames = chunkWorkspaceUpdate(hugeUpdate);
    expect(frames.length).toBeGreaterThan(1);
    for (const frame of frames) {
      expect(Buffer.byteLength(JSON.stringify(frame), "utf8")).toBeLessThanOrEqual(4 * 1024 * 1024);
    }
    const totalChanged = frames.reduce<number>(
      (sum, f) =>
        sum +
        array(optionalObject(optionalObject(optionalObject(f).workspace).value).changed).length,
      0,
    );
    expect(totalChanged).toBe(16);
  });
});

describe("Issue 3 — Bounded Semantic Tool Previews", () => {
  test("previewArguments preserves semantic targets across file, search, patch, TodoWrite, wait, and full-script exec within <= 1 KiB", () => {
    // 1. Codex exec > 768 B with comment + Promise.all + template literal past byte 512
    const bigScript = [
      '// @exec: {"yield_time_ms": 5000}',
      "// 核对跨平台未读计数",
      `const pad = "${"p".repeat(600)}";`,
      "await Promise.all([",
      '  tools.exec_command({ cmd: "rg unread macos" }),',
      // biome-ignore lint/suspicious/noTemplateCurlyInString: Literal JS snippet fixture for previewArguments.
      "  tools.exec_command({ cmd: `tail -n 200 ${pad}` }),",
      '  tools.apply_patch({ input: "*** Update File: crates/kite-agent/src/lib.rs\\n+a\\n-b" }),',
      "]);",
    ].join("\n");
    expect(Buffer.byteLength(bigScript)).toBeGreaterThan(INLINE_TOOL_BYTES);
    const execPreview = previewArguments(bigScript, "exec");
    expect(Buffer.byteLength(JSON.stringify(execPreview), "utf8")).toBeLessThanOrEqual(1024);
    expect(execPreview.comment).toBe("核对跨平台未读计数");
    expect(execPreview._kite_exec_calls).toEqual([
      { tool: "exec_command", firstStringArg: "rg unread macos" },
      { tool: "exec_command", firstStringArg: "tail -n 200" },
      { tool: "apply_patch", firstStringArg: "*** Update File: crates/kite-agent/src/lib.rs" },
    ]);

    // 2. apply_patch raw text > 768 B preserves file headers + +/- counts
    const bigPatch = [
      "*** Begin Patch",
      "*** Update File: crates/kite-agent/src/tool_activity.rs",
      "@@",
      "+added1",
      "+added2",
      "-removed1",
      ...Array.from({ length: 40 }, (_, i) => ` context line ${i} ${"z".repeat(20)}`),
      "*** Add File: crates/kite-agent/src/new_file.rs",
      "+hello",
      "*** End Patch",
    ].join("\n");
    const patchPreview = previewArguments(bigPatch, "apply_patch");
    expect(Buffer.byteLength(JSON.stringify(patchPreview), "utf8")).toBeLessThanOrEqual(1024);
    expect(patchPreview._kite_patch).toEqual({
      files: [
        { path: "crates/kite-agent/src/tool_activity.rs", kind: "update", added: 2, removed: 1 },
        { path: "crates/kite-agent/src/new_file.rs", kind: "add", added: 1, removed: 0 },
      ],
    });

    // 3. TodoWrite > 768 B preserves active in_progress item
    const bigTodos = JSON.stringify({
      todos: [
        { content: "Done step", status: "completed" },
        {
          content: "Fix unread counter",
          activeForm: "Fixing unread counter",
          status: "in_progress",
        },
        ...Array.from({ length: 20 }, (_, i) => ({
          content: `Future step ${i} ${"w".repeat(40)}`,
          status: "pending",
        })),
      ],
    });
    const todoPreview = previewArguments(bigTodos, "TodoWrite");
    expect(Buffer.byteLength(JSON.stringify(todoPreview), "utf8")).toBeLessThanOrEqual(1024);
    expect(todoPreview.todos).toEqual([
      { content: "Fix unread counter", activeForm: "Fixing unread counter", status: "in_progress" },
    ]);

    // 4. Claude Agent/Grep/Read/write_stdin/kite_session_wait_any preserve key targets
    const grepPreview = previewArguments(
      JSON.stringify({ pattern: "unread_count", path: "macos/Kite", extra: "x".repeat(900) }),
      "Grep",
    );
    expect(grepPreview).toEqual({ pattern: "unread_count", path: "macos/Kite" });

    const waitPreview = previewArguments(
      JSON.stringify({ session_id: 42, chars: "", extra: "x".repeat(900) }),
      "write_stdin",
    );
    expect(waitPreview).toEqual({ session_id: 42, chars: "" });

    // B-14 Round 2 repro: 800 newlines MUST preserve non-empty semantic (never collapse to "").
    const newlineInputPreview = previewArguments(
      JSON.stringify({ session_id: 42, chars: "\n".repeat(800) }),
      "write_stdin",
    );
    expect(typeof newlineInputPreview.chars).toBe("string");
    expect((newlineInputPreview.chars as string).length).toBeGreaterThan(0);

    const subagentWaitPreview = previewArguments(
      JSON.stringify({
        session_ids: ["s1", "s2"],
        targets: [{ sessionId: "s1", label: "parser" }],
        extra: "x".repeat(900),
      }),
      "kite_session_wait_any",
    );
    expect(subagentWaitPreview.session_ids).toEqual(["s1", "s2"]);
    expect(subagentWaitPreview.targets).toEqual(["s1"]);

    // 5. extractOutputAnchor preserves session_id / CommandId when deferring >768 B tool output
    expect(extractOutputAnchor(`Process running with session ID 42\n${"x".repeat(2000)}`)).toBe(
      "Process running with session ID 42",
    );
    expect(extractOutputAnchor(`CommandId: cmd-abc-123\n${"x".repeat(2000)}`)).toBe(
      "CommandId: cmd-abc-123",
    );
    expect(extractOutputAnchor("normal output without ids\n".repeat(100))).toBe("");
  });

  test("B-15: Owner retains unpersisted content and emits failed (never completed) when persistence fails", async () => {
    const thread = crypto.randomUUID();
    const dir = join(root, "owner-b15");
    mkdirSync(dir, { recursive: true });
    atomic(join(dir, "session.json"), {
      id: "e".repeat(32),
      thread,
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "",
      command: [process.execPath, "-e", ""],
      model: "",
    });
    // Case 1: Content writes keep failing while turn boundary WOULD succeed.
    // Owner MUST NOT write task_complete(failed=false) and MUST emit status="failed".
    const owner1 = new Owner(dir);
    try {
      const notifications: ObjectValue[] = [];
      const written: Array<{ id: string; type: string; payload: ObjectValue }> = [];
      owner1["notify"] = (method: string, params: ObjectValue) => {
        notifications.push({ method, params });
      };
      owner1["writeRecordDirect"] = (id: string, payload: ObjectValue, type = "response_item") => {
        if (type === "response_item") throw new Error("ENOSPC");
        written.push({ id, type, payload });
      };
      owner1["turn"] = "turn-b15-1";
      owner1["event"]({
        type: "assistant/message",
        seq: "lost-1",
        data: {
          message: { content: [{ type: "text", text: "must not drop" }] },
          delta: "must not drop",
        },
      });
      owner1["flushStream"](true);
      expect(owner1["unpersistedRecords"].length).toBe(1);
      expect(owner1["persistenceError"]).toBeDefined();

      owner1["finish"]("turn-b15-1", "completed");
      // Boundary MUST NOT have been written ahead of unpersisted message.
      expect(written).toHaveLength(0);
      const done = notifications.find((n) => n.method === "turn/completed");
      expect(optionalObject(optionalObject(done?.params).turn).status).toBe("failed");
      expect(
        optionalString(
          optionalObject(optionalObject(optionalObject(done?.params).turn).error).message,
        ),
      ).toContain("Cannot persist harness history");
    } finally {
      owner1.close();
    }

    // Case 2: Message A fails once, tool T arrives, then disk recovers.
    // History MUST be written strictly in original order [A, T, task_complete(failed=false)]
    // and persistenceError MUST clear so turn/completed reports "completed".
    const dir2 = join(root, "owner-b15-order");
    mkdirSync(dir2, { recursive: true });
    atomic(join(dir2, "session.json"), {
      id: "f".repeat(32),
      thread: crypto.randomUUID(),
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "",
      command: [process.execPath, "-e", ""],
      model: "",
    });
    const owner2 = new Owner(dir2);
    try {
      const notifications: ObjectValue[] = [];
      const written: Array<{ id: string; type: string; payload: ObjectValue }> = [];
      let failOnce = true;
      owner2["notify"] = (method: string, params: ObjectValue) => {
        notifications.push({ method, params });
      };
      owner2["writeRecordDirect"] = (id: string, payload: ObjectValue, type = "response_item") => {
        if (failOnce && id.endsWith(":msg-a")) {
          failOnce = false;
          throw new Error("transient ENOSPC");
        }
        written.push({ id, type, payload });
      };
      owner2["turn"] = "turn-b15-2";
      owner2["event"]({
        type: "assistant/message",
        seq: "msg-a",
        data: { message: { content: [{ type: "text", text: "A" }] } },
      });
      owner2["event"]({
        type: "tool/call",
        data: { callId: "t1", name: "bash", arguments: { command: "echo hi" } },
      });
      owner2["finish"]("turn-b15-2", "completed");

      expect(written.map((w) => w.type)).toEqual(["response_item", "response_item", "event_msg"]);
      expect(written[0]?.id.endsWith(":msg-a")).toBe(true);
      expect(written[1]?.id).toBe("turn-b15-2:t1");
      expect(written[2]?.payload.failed).toBe(false);
      expect(owner2["persistenceError"]).toBeUndefined();
      const done = notifications.find((n) => n.method === "turn/completed");
      expect(optionalObject(optionalObject(done?.params).turn).status).toBe("completed");
    } finally {
      owner2.close();
    }

    // Case 3 (B-15 Round 3 repro): 65-record overflow sets droppedRecord for that turn,
    // fails turn 1, and once disk recovers + failed boundary is confirmed, turn 2 on the
    // SAME Owner completes cleanly with status="completed".
    const dir3 = join(root, "owner-b15-overflow");
    mkdirSync(dir3, { recursive: true });
    atomic(join(dir3, "session.json"), {
      id: "2".repeat(32),
      thread: crypto.randomUUID(),
      provider: "antigravity",
      route: "",
      cwd: root,
      title: "",
      command: [process.execPath, "-e", ""],
      model: "",
    });
    const owner3 = new Owner(dir3);
    try {
      const notifications: ObjectValue[] = [];
      let diskFull = true;
      owner3["notify"] = (method: string, params: ObjectValue) => {
        notifications.push({ method, params });
      };
      owner3["writeRecordDirect"] = () => {
        if (diskFull) throw new Error("ENOSPC");
      };
      owner3["turn"] = "turn-overflow-1";
      for (let i = 0; i < 65; i++) {
        owner3["retainUnpersisted"](`drop-${i}`, {
          type: "message",
          role: "assistant",
          content: [],
        });
      }
      expect(owner3["droppedRecord"]).toBe(true);
      owner3["finish"]("turn-overflow-1", "completed");
      expect(
        optionalObject(
          optionalObject(notifications.filter((n) => n.method === "turn/completed").at(-1)?.params)
            .turn,
        ).status,
      ).toBe("failed");

      // Disk recovers: retryTerminal() drains all 64 buffered records, confirms failed
      // boundary for turn 1, and clears droppedRecord so turn 2 succeeds.
      diskFull = false;
      owner3["retryTerminal"]();
      expect(owner3["unpersistedRecords"]).toHaveLength(0);
      expect(owner3["droppedRecord"]).toBe(false);
      expect(owner3["persistenceError"]).toBeUndefined();

      owner3["turn"] = "turn-after-recovery-2";
      owner3["event"]({
        type: "assistant/message",
        seq: "ok-2",
        data: { message: { content: [{ type: "text", text: "Recovered cleanly" }] } },
      });
      owner3["finish"]("turn-after-recovery-2", "completed");
      expect(
        optionalObject(
          optionalObject(notifications.filter((n) => n.method === "turn/completed").at(-1)?.params)
            .turn,
        ).status,
      ).toBe("completed");
    } finally {
      owner3.close();
    }
  });
});
