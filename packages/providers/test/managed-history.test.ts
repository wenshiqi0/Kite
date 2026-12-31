// biome-ignore-all lint/complexity/useLiteralKeys: Drive the Owner's private native callbacks in isolation, without starting a model.
import { afterEach, beforeEach, expect, test } from "bun:test";
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import { type ObjectValue, object, parse, type SessionRecord, string } from "@kite/protocol";
import { lines as readLines } from "@kite/runtime";
import { historyTurn } from "../src/acp-history";
import { catalogWrite } from "../src/catalog";
import { sessionHandoffBrief } from "../src/handoff";
import { harnessDirectory, migrationContext } from "../src/harness";
import { historyProjection } from "../src/history";
import { Owner } from "../src/owner";

const thread = "12345678-1234-4234-8234-123456789abc";
let home: string, path: string, file: string, record: SessionRecord, owner: Owner;
let previous: string | undefined, previousState: string | undefined;
beforeEach(async () => {
  previous = process.env.HOME;
  previousState = process.env.KITE_HARNESS_STATE_DIR;
  home = mkdtempSync(join(tmpdir(), "kite-managed-history-"));
  process.env.HOME = home;
  process.env.KITE_HARNESS_STATE_DIR = join(home, "harnesses");
  path = harnessDirectory(thread);
  mkdirSync(path);
  file = join(path, "history.jsonl");
  record = {
    id: "a".repeat(32),
    provider: "antigravity",
    title: "test",
    cwd: home,
    reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
  };
  await catalogWrite({ revision: 0, sessions: [record] });
  writeFileSync(
    join(path, "session.json"),
    JSON.stringify({ ...record, thread, model: "fixture", command: [] }),
  );
  owner = new Owner(path);
  owner["turn"] = "t";
  owner["turnBoundary"]("t", "task_started");
});
afterEach(() => {
  owner.close();
  if (previous === undefined) delete process.env.HOME;
  else process.env.HOME = previous;
  if (previousState === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
  else process.env.KITE_HARNESS_STATE_DIR = previousState;
  rmSync(home, { recursive: true, force: true });
});

function update(text: string, delta: string, seq = "reply") {
  owner["event"]({
    type: "assistant/message",
    seq,
    data: { message: { content: [{ type: "text", text }] }, delta },
  });
}
async function page(after?: string) {
  const result = await historyProjection(file, undefined, after);
  const first = result.indexOf(10);
  const second = result.indexOf(10, first + 1);
  const controls = Number(result.subarray(first + 1, second).toString());
  return result
    .subarray(second + 1 + controls)
    .toString()
    .trim()
    .split("\n")
    .map((line) => object(parse(line)));
}
const lines = () =>
  readFileSync(file, "utf8")
    .trim()
    .split("\n")
    .map((line) => object(parse(line)));
function snapshot(text: string, id?: string) {
  return `${JSON.stringify({
    id,
    type: "response_item",
    payload: { type: "message", role: "assistant", content: text },
  })}\n`;
}

test("one thousand live deltas persist one final message and round-trip via ACP and handoff", async () => {
  const deltas: string[] = [];
  owner["notify"] = (method, params) => {
    if (method === "item/agentMessage/delta") deltas.push(string(params.delta));
  };
  let text = "";
  for (let i = 0; i < 1000; i++) {
    const delta = "x".repeat(i < 480 ? 21 : 20);
    text += delta;
    update(text, delta);
  }
  owner["finish"]("t", "completed");
  expect(deltas).toHaveLength(1000);
  expect(deltas.join("")).toBe(text);
  expect(statSync(file).size).toBeLessThan(22000);
  expect(lines().filter((row) => row.type === "response_item")).toHaveLength(1);
  expect(historyTurn(record, "t")?.reply).toBe(text);
  expect((await sessionHandoffBrief(record.id)).recent_summary.match(/Assistant:/g)).toHaveLength(
    1,
  );
});

test("timer and size checkpoints recover a live tail, append by cursor and disappear after cancellation", async () => {
  update("first", "first");
  for (let i = 0; i < 50 && lines().length === 1; i++) await Bun.sleep(20);
  expect(lines().at(-1)?.type).toBe("kite_stream");
  const initial = await page();
  expect(initial).toHaveLength(2);
  expect(JSON.stringify(initial[1])).toContain("first");
  const delta = "新".repeat(24000);
  update(`first${delta}`, delta);
  const next = await page(string(initial[0]?.end));
  expect(next).toHaveLength(2);
  expect(next[1]?.id).toBe(initial[1]?.id);
  expect(JSON.stringify(next[1])).toContain(`first${delta}`);
  expect((await sessionHandoffBrief(record.id)).recent_summary).toStartWith("Assistant: first新");
  expect(historyTurn(record, "t")).toBeUndefined();
  update(`first${delta}!`, "!");
  owner["finish"]("t", "interrupted");
  expect(historyTurn(record, "t")).toMatchObject({
    lastTurnStatus: "interrupted",
    reply: `first${delta}!`,
  });
  expect((await page()).slice(1)).toHaveLength(1);
  expect(migrationContext(path)).not.toContain('"prefix"');
});

test("tool and user boundaries preserve order, failure and independent message identities", () => {
  update("before", "before", "one");
  owner["event"]({ type: "tool/call", data: { callId: "tool", name: "check", arguments: "{}" } });
  owner["event"]({
    type: "tool/result",
    data: { message: { toolCallId: "tool", content: [{ type: "text", text: "ok" }] } },
  });
  update("after", "after", "two");
  owner["userMessage"]([{ type: "text", text: "follow-up" }]);
  update("again", "again", "three");
  owner["finish"]("t", "failed");
  expect(lines().map((r) => object(r.payload).type)).toEqual([
    "task_started",
    "message",
    "function_call",
    "function_call_output",
    "message",
    "message",
    "message",
    "task_complete",
  ]);
  expect(historyTurn(record, "t")).toMatchObject({
    reply: "before\n\nafter\n\nagain",
    lastTurnStatus: "failed",
    tools: [{ output: "ok" }],
  });
});

test("legacy snapshots coalesce only by ID within a turn and ignore torn tails", async () => {
  appendFileSync(
    file,
    snapshot("H", "a") +
      snapshot("He", "a") +
      snapshot("Hel", "a") +
      snapshot("Hel", "b") +
      snapshot("!") +
      snapshot("!"),
  );
  owner["turnBoundary"]("t", "task_complete");
  owner["turnBoundary"]("second", "task_started");
  appendFileSync(file, snapshot("new", "a"));
  owner["turnBoundary"]("second", "task_complete");
  appendFileSync(file, '{"id":"torn"');
  expect(historyTurn(record, "t")?.reply).toBe("Hel\n\nHel\n\n!\n\n!");
  expect(historyTurn(record)?.reply).toBe("new");
  expect((await sessionHandoffBrief(record.id)).recent_summary).toBe(
    ["Hel", "Hel", "!", "!", "new"].map((t) => `Assistant: ${t}`).join("\n\n"),
  );
});

test("bounded legacy read keeps the last snapshot beyond 4 MiB without leaking into another turn", () => {
  const rows: string[] = [];
  for (let i = 1; i <= 500; i++) rows.push(snapshot("z".repeat(i * 40), "a"));
  appendFileSync(file, rows.join(""));
  owner["turnBoundary"]("t", "task_complete");
  owner["turnBoundary"]("other", "task_started");
  appendFileSync(file, snapshot("another", "a"));
  owner["turnBoundary"]("other", "task_complete");
  expect(statSync(file).size).toBeGreaterThan(4 * 1024 * 1024);
  expect(historyTurn(record, "t")).toMatchObject({ reply: "z".repeat(20000), truncated: true });
  expect(historyTurn(record, "other")?.reply).toBe("another");
});

test("mixed content stays ordered when the trailing text streams", async () => {
  const media = { type: "resource", resource: { text: "caption" } };
  const send = (content: ObjectValue[], delta: string) =>
    owner["event"]({
      type: "assistant/message",
      seq: "mixed",
      data: { message: { content }, delta },
    });
  send([media], "");
  send([media, { type: "text", text: "msg" }], "msg");
  owner["checkpoint"]();
  const live = await page();
  expect(JSON.stringify(live.at(-1))).toContain("caption");
  expect(JSON.stringify(live.at(-1))).toContain("msg");
  owner["finish"]("t", "completed");
  expect(historyTurn(record)?.reply).toBe("caption\nmsg");
});

test("a failed final write releases the live turn and retries only its history", () => {
  const prior = join(path, "prior");
  update("retained", "retained");
  renameSync(file, prior);
  mkdirSync(file);
  try {
    owner["finish"]("t", "completed");
    expect(owner["turn"]).toBeUndefined();
    expect(owner["lastStatus"]).toBe("failed");
    expect(object(parse(readFileSync(join(path, "state.json"), "utf8"))).status).toBe("failed");
  } finally {
    rmSync(file, { recursive: true });
    renameSync(prior, file);
  }
  owner["retryTerminal"]();
  owner["retryTerminal"]();
  expect(historyTurn(record, "t")).toMatchObject({ reply: "retained", lastTurnStatus: "failed" });
  expect(lines()).toHaveLength(3);
});

test("streamed owner lifecycle emits item/started, deltas, item/completed and replays active stream on thread/resume", async () => {
  const sockPath = join(path, "resume-stream.sock");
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
          1024 * 1024,
        )) {
          received.push(object(parse(line)));
        }
      } catch {
        /* socket closed on teardown */
      }
    })();
    const send = (msg: ObjectValue) => socket.write(`${JSON.stringify(msg)}\n`);
    return { socket, received, send };
  };

  const clientA = await connectClient();
  const clientB = await connectClient();
  try {
    // Emit initial streamed chunks while clientA is attached (before clientB calls thread/resume).
    update("Hello ", "Hello ", "reply-1");
    await Bun.sleep(20);
    expect(clientA.received.map((m) => m.method)).toEqual([
      "item/started",
      "item/agentMessage/delta",
    ]);

    // Mid-stream observer reconnects via thread/resume: only clientB receives turn/started + item/started prefix.
    const aCountBeforeResume = clientA.received.length;
    clientB.received.length = 0;
    clientB.send({ id: "r1", method: "thread/resume", params: { threadId: thread } });
    for (let i = 0; i < 50 && !clientB.received.some((m) => m.id === "r1"); i++)
      await Bun.sleep(10);

    expect(clientA.received).toHaveLength(aCountBeforeResume);
    expect(clientB.received.map((m) => m.method ?? "reply")).toEqual([
      "turn/started",
      "item/started",
      "reply",
    ]);
    expect(object(object(clientB.received[1]?.params).item)).toMatchObject({
      type: "agentMessage",
      text: "Hello ",
    });

    // Subsequent delta and turn completion reach both clients cleanly.
    update("Hello world", "world", "reply-1");
    owner["finish"]("t", "completed");
    for (let i = 0; i < 50 && !clientB.received.some((m) => m.method === "turn/completed"); i++)
      await Bun.sleep(10);

    expect(clientB.received.map((m) => m.method ?? "reply")).toEqual([
      "turn/started",
      "item/started",
      "reply",
      "item/agentMessage/delta",
      "item/completed",
      "turn/completed",
    ]);
    const completed = clientB.received.find((m) => m.method === "item/completed");
    expect(object(object(completed?.params).item)).toMatchObject({
      type: "agentMessage",
      text: "Hello world",
    });
  } finally {
    clientA.socket.destroy();
    clientB.socket.destroy();
    server.close();
  }
});
