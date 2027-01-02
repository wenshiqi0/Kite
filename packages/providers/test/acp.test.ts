import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  array,
  type Json,
  type ObjectValue,
  object,
  preferredProviderSelection,
  type RpcMessage,
  type SessionRecord,
  string,
} from "@kite/protocol";
import { ACP_PLACEMENT_METHOD } from "@kite/protocol/acp";
import { startTicks } from "@kite/runtime";
import { type AcpBackend, type AcpRepository, KiteAcp, kiteAcpConnector } from "../src/acp";
import { selectModel } from "../src/acp-backend";
import { AcpControl } from "../src/acp-control";
import { historyRecentTurns, historyTurn, latestHistorySummary } from "../src/acp-history";
import { acpTurnSettings, inspectOwner } from "../src/acp-owner";
import { saveTurn } from "../src/acp-state";
import { catalogRead } from "../src/catalog";

const directories: string[] = [];
afterEach(() => {
  for (const dir of directories.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function directory() {
  const dir = mkdtempSync(join(tmpdir(), "kite-network-acp-"));
  directories.push(dir);
  return dir;
}
const until = async (check: () => boolean) => {
  for (let n = 0; n < 200; n++) {
    if (check()) return;
    await Bun.sleep(5);
  }
  throw new Error("ACP condition timed out");
};
const antigravitySettings = [
  {
    id: "tool_permission",
    currentValue: "turbo",
    options: [{ value: "default" }, { value: "turbo" }],
  },
];
function fixture(placement?: () => Promise<number | null>) {
  const root = directory(),
    records: SessionRecord[] = [
      { id: "a".repeat(32), provider: "ply", cwd: root, title: "mini" },
      { id: "b".repeat(32), provider: "ply", cwd: root, title: "local" },
    ],
    outputs: RpcMessage[] = [],
    owners = new Map<
      string,
      {
        event: (message: RpcMessage) => void;
        request: (message: RpcMessage) => void;
        calls: [string, Json][];
        writes: RpcMessage[];
        active: boolean;
        closed: boolean;
      }
    >();
  let created = 0;
  const repository: AcpRepository = {
    list: async () => records,
    async create(provider, cwd, title) {
      created++;
      if (provider !== "codex" && provider !== "ply" && provider !== "dsh")
        throw new Error("unexpected fixture provider");
      const record: SessionRecord = {
        id: "c".repeat(32),
        provider,
        cwd,
        title,
      };
      records.push(record);
      return record;
    },
  };
  const agent = new KiteAcp(
    {
      machine: "mini",
      terminalPath: "/owned/herdr-core",
      workspaces: [root],
      stateDirectory: root,
      defaultProvider: "ply",
      repository,
      ...(placement ? { placement } : {}),
      async backend(record, event, request): Promise<AcpBackend> {
        const owner = {
          event,
          request,
          calls: [] as [string, Json][],
          writes: [] as RpcMessage[],
          active: false,
          closed: false,
        };
        owners.set(record.id, owner);
        return {
          thread: `thread-${record.id}`,
          model: "model",
          effort: "",
          ...(record.provider === "antigravity" ? { settings: antigravitySettings } : {}),
          async call(method, params) {
            owner.calls.push([method, params]);
            if (method === "thread/read") {
              return {
                thread: {
                  id: `thread-${record.id}`,
                  status: { type: owner.active ? "active" : "idle" },
                },
              };
            }
            if (method === "thread/turns/list") {
              if (record.provider === "codex") throw new Error("thread is not materialized yet");
              return { data: owner.active ? [{ id: "turn", status: "inProgress" }] : [] };
            }
            if (method === "turn/start") {
              owner.active = true;
              return { turn: { id: "turn" } };
            }
            if (method === "turn/interrupt") {
              owner.active = false;
              owner.event({
                method: "turn/completed",
                params: {
                  threadId: `thread-${record.id}`,
                  turn: { id: "turn", status: "interrupted" },
                },
              });
            }
            return {};
          },
          write(message) {
            owner.writes.push(message);
          },
          close() {
            owner.closed = true;
          },
        };
      },
    },
    (message) => outputs.push(message),
  );
  const initialize = () =>
      agent.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } }),
    resume = (id: string) =>
      agent.receive({
        id: 2,
        method: "session/resume",
        params: { sessionId: id, cwd: root, mcpServers: [] },
      });
  return { root, records, outputs, owners, agent, initialize, resume, created: () => created };
}

test("resource placement checks cwd and provider without starting an owner", async () => {
  let samples = 0;
  const f = fixture(async () => ++samples);
  const outside = directory();
  symlinkSync(outside, join(f.root, "escape"));
  await f.initialize();
  const capabilities = object(object(object(f.outputs[0]?.result)._meta).kite);
  expect(array(capabilities.controlMethods)).toContain(ACP_PLACEMENT_METHOD);
  const probe = (cwd: string, provider: string) =>
    f.agent.receive({ id: 2, method: ACP_PLACEMENT_METHOD, params: { cwd, provider } });
  await probe(f.root, "codex");
  expect(f.outputs.at(-1)?.result).toEqual({ score: 1 });
  await probe(f.root, "claude");
  expect(f.outputs.at(-1)?.error).toBeDefined();
  await probe(join(f.root, "escape"), "codex");
  expect(f.outputs.at(-1)?.error).toBeDefined();
  expect(samples).toBe(1);
  expect(f.created()).toBe(0);
  expect(f.owners.size).toBe(0);
});
test("ACP session listing is read-only and rejects workspace and symlink escapes", async () => {
  const f = fixture(),
    outside = directory();
  mkdirSync(join(f.root, "nested"));
  symlinkSync(outside, join(f.root, "escape"));
  await f.initialize();
  expect(object(object(f.outputs[0]?.result).agentCapabilities).loadSession).toBe(false);
  await f.agent.receive({ id: 3, method: "session/list", params: {} });
  expect(f.owners.size).toBe(0);
  for (const cwd of [outside, join(f.root, "escape"), "relative"]) {
    await f.agent.receive({ id: 4, method: "session/new", params: { cwd, mcpServers: [] } });
    expect(f.outputs.at(-1)?.error).toBeDefined();
  }
  expect(f.created()).toBe(0);
  f.agent.close();
});
test("permissions bind the ACP response to the original session even when native IDs collide", async () => {
  const f = fixture();
  await f.initialize();
  for (const record of f.records) await f.resume(record.id);
  for (const record of f.records)
    f.owners.get(record.id)?.request({
      id: "same-native-id",
      method: "item/commandExecution/requestApproval",
      params: {
        threadId: `thread-${record.id}`,
        turnId: "turn",
        command: "bun run typecheck",
        cwd: f.root,
      },
    });
  const requests = f.outputs.filter((message) => message.method === "session/request_permission");
  expect(requests.length).toBe(2);
  expect(requests[0]?.id).not.toBe(requests[1]?.id);
  await f.agent.receive({
    id: requests[0]?.id ?? null,
    result: { outcome: { outcome: "selected", optionId: "allow-once" } },
  });
  expect(f.owners.get(f.records[0]?.id || "")?.writes).toEqual([
    { id: "same-native-id", result: { decision: "accept" } },
  ]);
  expect(f.owners.get(f.records[1]?.id || "")?.writes).toEqual([]);
  await f.agent.receive({
    id: requests[0]?.id ?? null,
    result: { outcome: { outcome: "selected", optionId: "allow-once" } },
  });
  expect(f.owners.get(f.records[0]?.id || "")?.writes.length).toBe(1);
  f.agent.close();
});
test("prompt cancellation reaches its owner while another session stays attached", async () => {
  const f = fixture();
  await f.initialize();
  const id = f.records[0]?.id || "";
  await f.resume(id);
  await f.resume(f.records[1]?.id || "");
  const pending = f.agent.receive({
    id: 9,
    method: "session/prompt",
    params: { sessionId: id, prompt: [{ type: "text", text: "build" }] },
  });
  await until(() => f.owners.get(id)?.active === true);
  await f.agent.receive({ method: "session/cancel", params: { sessionId: id } });
  await pending;
  expect(f.outputs.find((r) => r.id === 9)?.result).toMatchObject({ stopReason: "cancelled" });
  expect(f.owners.get(f.records[1]?.id || "")?.calls).toEqual([]);
  f.agent.close();
});
test("Codex ACP starts the first turn from live thread status and rejects an active thread", async () => {
  const f = fixture();
  await f.initialize();
  await f.agent.receive({
    id: 2,
    method: "session/new",
    params: { cwd: f.root, mcpServers: [], _meta: { kite: { provider: "codex" } } },
  });
  const id = String(object(f.outputs.find((r) => r.id === 2)?.result).sessionId),
    owner = f.owners.get(id);
  if (!owner) throw new Error("Codex owner not attached");
  const prompt = (requestId: number) =>
    f.agent.receive({
      id: requestId,
      method: "session/prompt",
      params: { sessionId: id, prompt: [{ type: "text", text: "inspect" }] },
    });

  owner.active = true;
  await prompt(3);
  expect(f.outputs.find((r) => r.id === 3)?.error?.message).toBe(
    "remote session already has an active turn",
  );
  expect(owner.calls.map(([method]) => method)).toEqual(["thread/read"]);

  owner.active = false;
  const first = prompt(4);
  await until(() => owner.active);
  expect(owner.calls.slice(1).map(([method]) => method)).toEqual(["thread/read", "turn/start"]);
  // PR #97 B-1: legacy strict Codex ACP prompt must explicitly pass approvalPolicy="on-request"
  // so it never deletes an existing manual override or falls back to host config.toml="never".
  expect(owner.calls[2]?.[1]).toMatchObject({ approvalPolicy: "on-request" });
  owner.event({
    method: "turn/completed",
    params: { threadId: `thread-${id}`, turn: { id: "turn", status: "completed" } },
  });
  await first;
  expect(f.outputs.find((r) => r.id === 4)?.result).toMatchObject({ stopReason: "end_turn" });
  f.agent.close();
});
test("streamed assistant deltas are not repeated by the final completed item", async () => {
  const f = fixture();
  await f.initialize();
  const id = f.records[0]?.id || "";
  await f.resume(id);
  const pending = f.agent.receive({
    id: 9,
    method: "session/prompt",
    params: { sessionId: id, prompt: [{ type: "text", text: "build" }] },
  });
  await until(() => f.owners.get(id)?.active === true);
  const owner = f.owners.get(id);
  expect(owner).toBeDefined();
  owner?.event({
    method: "item/agentMessage/delta",
    params: { threadId: `thread-${id}`, itemId: "answer", delta: "passed" },
  });
  owner?.event({
    method: "item/completed",
    params: {
      threadId: `thread-${id}`,
      item: { id: "answer", type: "agentMessage", text: "passed" },
    },
  });
  owner?.event({
    method: "turn/completed",
    params: { threadId: `thread-${id}`, turn: { id: "turn", status: "completed" } },
  });
  await pending;
  const chunks = f.outputs
    .filter((r) => r.method === "session/update")
    .map((r) => object(object(r.params).update));
  expect(
    chunks
      .filter((r) => r.sessionUpdate === "agent_message_chunk")
      .map((r) => object(r.content).text),
  ).toEqual(["passed"]);
  f.agent.close();
});
test("disconnect detaches the transport without cancelling or replaying its remote turn", async () => {
  const f = fixture();
  await f.initialize();
  const id = f.records[0]?.id || "";
  await f.resume(id);
  const pending = f.agent.receive({
    id: 9,
    method: "session/prompt",
    params: { sessionId: id, prompt: [{ type: "text", text: "build" }] },
  });
  await until(() => f.owners.get(id)?.active === true);
  f.agent.close();
  await pending;
  const owner = f.owners.get(id);
  expect(owner?.closed).toBe(true);
  expect(owner?.active).toBe(true);
  expect(owner?.calls.filter(([method]) => method === "turn/start").length).toBe(1);
  expect(owner?.calls.some(([method]) => method === "turn/interrupt")).toBe(false);
});

test("legacy ACP prompts retain the strict approval path with an Antigravity Turbo owner", async () => {
  const f = fixture();
  const record = f.records[0];
  if (!record) throw new Error("missing fixture record");
  record.provider = "antigravity";
  await f.initialize();
  await f.resume(record.id);
  const pending = f.agent.receive({
    id: 9,
    method: "session/prompt",
    params: { sessionId: record.id, prompt: [{ type: "text", text: "owned" }] },
  });
  const owner = f.owners.get(record.id);
  await until(() => owner?.active === true);
  expect(owner?.calls.find(([method]) => method === "turn/start")?.[1]).toMatchObject({
    sessionSettings: { tool_permission: "default" },
  });
  f.agent.close();
  await pending;
});

function controlFixture(
  overrides: {
    discard?: (record: SessionRecord) => Promise<void>;
    failConnect?: () => Error | undefined;
    onBackendConnect?: (record: SessionRecord) => void | Promise<void>;
    onList?: () => void | Promise<void>;
    allowRemove?: boolean;
    humanAvailable?: boolean;
  } = {},
) {
  const root = directory();
  const records: SessionRecord[] = [];
  const runs = new Map<string, { turn: string; params: Json; send(message: RpcMessage): void }>();
  const writes = new Map<string, RpcMessage[]>();
  const endings = new Map<string, string>();
  const steers: Json[] = [];
  const fixture = kiteAcpConnector({
    machine: "owned-fixture",
    terminalPath: "unused",
    workspaces: [root],
    defaultProvider: "codex",
    stateDirectory: root,
    humanAvailable: async () => overrides.humanAvailable ?? true,
    ...(overrides.discard ? { discard: overrides.discard } : {}),
    repository: {
      list: async () => {
        await overrides.onList?.();
        return records;
      },
      async create(provider, cwd, title, delegation, selection) {
        if (provider !== "codex" && provider !== "ply" && provider !== "antigravity")
          throw new Error("unexpected provider");
        const row: SessionRecord = {
          id: crypto.randomUUID().replaceAll("-", ""),
          provider,
          cwd,
          title,
          ...(delegation ? { delegation } : {}),
          ...(selection ? { acp_selection: selection } : {}),
        };
        records.push(row);
        return row;
      },
      async configure(id, selection) {
        const row = records.find((item) => item.id === id);
        if (row) row.acp_selection = selection;
      },
      ...(overrides.allowRemove === false
        ? {}
        : {
            async remove(id: string) {
              const index = records.findIndex((item) => item.id === id);
              if (index >= 0) records.splice(index, 1);
            },
          }),
    },
    inspect: async (record) => {
      if (record.archived) return { state: "released" };
      const run = runs.get(record.id);
      const status = endings.get(record.id);
      return run
        ? { state: "working", activeTurnId: run.turn }
        : { state: "idle", ...(status ? { lastTurnStatus: status } : {}) };
    },
    release: async (record) => {
      record.archived = true;
    },
    async backend(record, event) {
      await overrides.onBackendConnect?.(record);
      const connectError = overrides.failConnect?.();
      if (connectError) throw connectError;
      const thread = `thread-${record.id}`;
      const recordedWrites: RpcMessage[] = [];
      writes.set(record.id, recordedWrites);
      return {
        thread,
        model: "fixture",
        effort: "high",
        ...(record.provider === "ply"
          ? {
              settings: [
                {
                  id: "approval_mode",
                  currentValue: "bypass",
                  options: [{ value: "bypass" }, { value: "ask" }],
                },
              ],
            }
          : {}),
        ...(record.provider === "antigravity" ? { settings: antigravitySettings } : {}),
        models: [
          {
            model: "fixture",
            defaultReasoningEffort: "high",
            supportedReasoningEfforts: [{ reasoningEffort: "high" }, { reasoningEffort: "low" }],
            serviceTiers: [{ id: "priority" }],
          },
        ],
        async call(method, params) {
          if (method === "turn/start") {
            const turn = crypto.randomUUID();
            const send = (message: RpcMessage) =>
              event({
                ...message,
                params: {
                  threadId: thread,
                  turnId: turn,
                  ...object(message.params ?? {}),
                },
              });
            runs.set(record.id, { turn, params, send });
            return { turn: { id: turn } };
          }
          if (method === "turn/steer") steers.push(params);
          if (method === "turn/interrupt") finish(record.id, "interrupted");
          return {};
        },
        write(message) {
          recordedWrites.push(message);
        },
        close() {},
      };
    },
  });
  function finish(id: string, status = "completed") {
    const binding = runs.get(id);
    if (!binding) throw new Error("owner unavailable");
    runs.delete(id);
    endings.set(id, status);
    binding.send({ method: "turn/completed", params: { turn: { id: binding.turn, status } } });
  }
  async function client() {
    let sequence = 1;
    const outputs = new Map<string | number, RpcMessage>();
    const agent = fixture((message) => {
      if (typeof message.id === "number") outputs.set(message.id, message);
    });
    async function call(method: string, params: Json = {}) {
      const id = sequence++;
      await agent.receive({ id, method, params });
      const response = outputs.get(id);
      if (response?.error) throw new Error(response.error.message);
      return object(response?.result);
    }
    await call("initialize", { protocolVersion: 1 });
    return { call, close: () => agent.close() };
  }
  const prompt = [{ type: "text", text: "owned turn" }];
  return { root, records, runs, writes, steers, finish, client, prompt };
}

test("v2 strict allowCommands accepts managed harness approvals without toolInput.cwd while enforcing explicit cwd", async () => {
  const f = controlFixture(),
    client = await f.client();
  const child = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: { kite: { provider: "antigravity", controlPlaneVersion: 2 } },
  });
  const id = string(child.sessionId);
  await client.call("_kite/session/submit", {
    sessionId: id,
    prompt: f.prompt,
    policy: "strict",
    allowCommands: ["bun run check"],
  });
  const run = f.runs.get(id);
  // Antigravity run_command omits toolInput.cwd and binds session cwd on params.cwd.
  run?.send({
    id: "ok-fallback",
    method: "item/commandExecution/requestApproval",
    params: {
      toolName: "run_command",
      toolInput: { command: "bun run check" },
      command: "bun run check",
      cwd: f.root,
    },
  });
  // Explicit toolInput.cwd outside session cwd must still be declined even if params.cwd matches.
  run?.send({
    id: "bad-cwd",
    method: "item/commandExecution/requestApproval",
    params: {
      toolName: "run_command",
      toolInput: { command: "bun run check", cwd: "/etc" },
      command: "bun run check",
      cwd: f.root,
    },
  });
  // Explicit null/non-string toolInput.cwd must be declined (fail-closed).
  run?.send({
    id: "null-cwd",
    method: "item/commandExecution/requestApproval",
    params: {
      toolName: "run_command",
      toolInput: { command: "bun run check", cwd: null },
      command: "bun run check",
      cwd: f.root,
    },
  });
  // Non-whitelisted command must still be declined.
  run?.send({
    id: "bad-cmd",
    method: "item/commandExecution/requestApproval",
    params: {
      toolName: "run_command",
      toolInput: { command: "rm -rf /tmp/x" },
      command: "rm -rf /tmp/x",
      cwd: f.root,
    },
  });
  // Non-object malformed toolInput must be declined (fail-closed).
  run?.send({
    id: "bad-input",
    method: "item/commandExecution/requestApproval",
    params: {
      toolName: "run_command",
      toolInput: "raw",
      command: "bun run check",
      cwd: f.root,
    },
  });
  expect(f.writes.get(id)).toEqual([
    { id: "ok-fallback", result: { decision: "accept" } },
    { id: "bad-cwd", result: { decision: "decline" } },
    { id: "null-cwd", result: { decision: "decline" } },
    { id: "bad-cmd", result: { decision: "decline" } },
    { id: "bad-input", result: { decision: "decline" } },
  ]);
  f.finish(id);
  client.close();
});

test("v2 pins the manual approval path for strict and human policies on Antigravity", async () => {
  const f = controlFixture(),
    client = await f.client();
  const child = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: { kite: { provider: "antigravity", controlPlaneVersion: 2 } },
  });
  const sessionId = string(child.sessionId);
  for (const policy of ["strict", "human_in_the_loop"]) {
    await client.call("_kite/session/submit", { sessionId, prompt: f.prompt, policy });
    expect(f.runs.get(sessionId)?.params).toMatchObject({
      sessionSettings: { tool_permission: "default" },
    });
    f.finish(sessionId);
  }
  client.close();
});

test("v2 human approval mode surfaces requests without automatically approving them", async () => {
  const f = controlFixture(),
    client = await f.client();
  const child = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "antigravity",
        controlPlaneVersion: 2,
        delegation: { policy: "human_in_the_loop" },
      },
    },
  });
  const sessionId = string(child.sessionId);
  await client.call("_kite/session/submit", {
    sessionId,
    prompt: f.prompt,
    allowCommands: ["bun run check"],
  });
  const run = f.runs.get(sessionId);
  run?.send({
    id: "native-approval",
    method: "item/commandExecution/requestApproval",
    params: { command: "bun run check", cwd: f.root },
  });
  expect(f.writes.get(sessionId) ?? []).toEqual([]);
  expect(await client.call("_kite/session/status", { sessionId })).toMatchObject({
    state: "waiting_approval",
    pendingInteraction: { id: "native-approval", command: "bun run check" },
  });
  run?.send({ method: "serverRequest/resolved", params: { requestId: "native-approval" } });
  expect((await client.call("_kite/session/status", { sessionId })).state).toBe("working");
  f.finish(sessionId);
  client.close();
});

test("v2 validates model and service tier, exposes question transitions and bounds encoded readback", async () => {
  const f = controlFixture(),
    author = await f.client(),
    observer = await f.client();
  const child = await author.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        model: "fixture",
        effort: "low",
        serviceTier: "priority",
        delegation: { policy: "human_in_the_loop" },
      },
    },
  });
  const id = string(child.sessionId);
  const send = (fields: Record<string, Json> = {}) =>
    author.call("_kite/session/submit", { sessionId: id, prompt: f.prompt, ...fields });
  await expect(send({ serviceTier: "bad" })).rejects.toThrow("service tier");
  await expect(send({ model: "unknown" })).rejects.toThrow("model unavailable");
  expect(f.runs.size).toBe(0);
  const turn = await send({ serviceTier: "fast", effort: "high" });
  const working = await observer.call("_kite/session/status", { sessionId: id });
  expect(working).toMatchObject({
    state: "working",
    activeTurnId: turn.turnId,
    model: "fixture",
    effort: "high",
    serviceTier: "priority",
  });
  const run = f.runs.get(id);
  expect(run?.params).toMatchObject({ model: "fixture", effort: "high", serviceTier: "priority" });
  author.close();
  expect(
    (await observer.call("_kite/session/wait_any", { sessionIds: [id], timeoutMs: 5 })).timedOut,
  ).toBe(true);
  expect(f.runs.size).toBe(1);
  const waiting = observer.call("_kite/session/wait_any", { sessionIds: [id], timeoutMs: 5000 });
  run?.send({
    id: "native-question",
    method: "item/tool/requestUserInput",
    params: {
      questions: [{ id: "path", question: "Which workspace?" }],
    },
  });
  const blocked = await waiting;
  expect(blocked).toMatchObject({ timedOut: false, sessionId: id });
  expect(array(blocked.sessions)[0]).toMatchObject({
    state: "waiting_question",
    pendingInteraction: { id: "native-question", question: "Which workspace?" },
  });
  run?.send({ method: "serverRequest/resolved", params: { requestId: "native-question" } });
  expect((await observer.call("_kite/session/status", { sessionId: id })).state).toBe("working");
  run?.send({
    method: "item/completed",
    params: {
      item: { id: "reply", type: "agentMessage", text: `${"\n`华😀".repeat(100_000)} final tail` },
    },
  });
  run?.send({
    method: "item/completed",
    params: {
      item: {
        id: "tool",
        type: "commandExecution",
        command: "bun run check",
        exitCode: 2,
        aggregatedOutput: `${"start\n".repeat(100_000)}tool tail`,
      },
    },
  });
  f.finish(id);
  const read = (maxBytes?: number) =>
    observer.call("_kite/session/read", { sessionId: id, turnId: turn.turnId, maxBytes });
  await expect(read(262145)).rejects.toThrow("limit");
  for (const size of [1024, 65536, 262144]) {
    const result = await read(size);
    expect(Buffer.byteLength(JSON.stringify(result))).toBeLessThanOrEqual(size);
    expect(result.truncated).toBe(true);
    expect(string(result.reply).endsWith("final tail")).toBe(true);
    expect(string(result.reply)).not.toContain("\ufffd");
    expect(array(result.tools)[0]).toMatchObject({ exitCode: 2, status: "failed" });
  }
  expect((await observer.call("_kite/session/release", { sessionId: id })).state).toBe("released");
  expect((await read(1024)).truncated).toBe(true);
  observer.close();
});

test("v2 rejects path traversal and attachment escape, permits separate linked worktrees and forces release explicitly", async () => {
  const f = controlFixture(),
    client = await f.client();
  const repo = join(f.root, "repository"),
    first = join(f.root, "first"),
    second = join(f.root, "second");
  const git = async (...args: string[]) => {
    const child = Bun.spawn(["git", "-C", repo, ...args], {
      stdin: "ignore",
      stdout: "ignore",
      stderr: "ignore",
    });
    expect(await child.exited).toBe(0);
  };
  mkdirSync(repo);
  await git("init");
  await git(
    "-c",
    "user.name=Fixture",
    "-c",
    "user.email=fixture@example.invalid",
    "commit",
    "--allow-empty",
    "-m",
    "owned",
  );
  await git("worktree", "add", "-b", "first", first);
  await git("worktree", "add", "-b", "second", second);
  const spawn = (cwd: string, provider = "codex", policy = "strict") =>
    client.call("session/new", {
      cwd,
      mcpServers: [],
      _meta: {
        kite: { provider, delegation: { worktreeIsolated: true, writeLock: true, policy } },
      },
    });
  await expect(spawn(repo)).rejects.toThrow("linked Git worktree");
  await expect(spawn(first, "codex", "isolated_auto")).rejects.toThrow("not enabled");
  const one = string((await spawn(first)).sessionId);
  const two = string((await spawn(second, "ply", "isolated_auto")).sessionId);
  symlinkSync(join(directory(), "missing"), join(first, "escape"));
  const submit = (id: string, blocks: Json = f.prompt) =>
    client.call("_kite/session/submit", { sessionId: id, prompt: blocks });
  for (const uri of [
    `file://${first}/escape`,
    `file://${repo}/../first/some.txt`,
    "https://example.invalid/a",
  ]) {
    await expect(submit(one, [{ type: "resource_link", uri }])).rejects.toThrow();
  }
  const allowed = join(first, "owned file.txt");
  writeFileSync(allowed, "owned attachment");
  await submit(one, [{ type: "resource_link", uri: allowed }]);
  expect(f.runs.get(one)?.params).toMatchObject({
    input: [{ type: "text", text: `file://${first}/owned%20file.txt` }],
  });
  await submit(two);
  expect(f.runs.get(two)?.params).toMatchObject({
    _kiteDelegationPolicy: "isolated_auto",
    sessionSettings: { approval_mode: "bypass" },
  });
  await expect(spawn(first)).rejects.toThrow("workspace");
  expect((await client.call("_kite/session/release", { sessionId: one })).released).toBe(false);
  expect(
    (await client.call("_kite/session/release", { sessionId: one, forceCancel: true })).state,
  ).toBe("released");
  expect(f.runs.has(two)).toBe(true);
  f.finish(two);
  // B-4: human_in_the_loop + worktreeIsolated session explicitly submitting isolated_auto
  // passes _kiteDelegationPolicy: "isolated_auto" alongside sessionSettings.
  const hitlIsolated = string((await spawn(second, "ply", "human_in_the_loop")).sessionId);
  await client.call("_kite/session/submit", {
    sessionId: hitlIsolated,
    policy: "isolated_auto",
    prompt: f.prompt,
  });
  expect(f.runs.get(hitlIsolated)?.params).toMatchObject({
    _kiteDelegationPolicy: "isolated_auto",
    sessionSettings: { approval_mode: "bypass" },
  });
  f.finish(hitlIsolated);
  client.close();
});

test("short waits return the completed reply and release is idempotent", async () => {
  const f = controlFixture(),
    client = await f.client();
  const id = string(
    (
      await client.call("session/new", {
        cwd: f.root,
        mcpServers: [],
        _meta: { kite: { controlPlaneVersion: 2 } },
      })
    ).sessionId,
  );
  const result = client.call("_kite/session/submit", {
    sessionId: id,
    prompt: f.prompt,
    waitMs: 1000,
  });
  await until(() => f.runs.has(id));
  f.runs.get(id)?.send({
    method: "item/completed",
    params: {
      item: { id: "recap", type: "agentMessage", text: "owned reply" },
    },
  });
  f.finish(id);
  expect(await result).toMatchObject({
    completed: true,
    reply: "owned reply",
    stopReason: "end_turn",
  });
  for (let i = 0; i < 2; i++) {
    expect(await client.call("_kite/session/release", { sessionId: id })).toMatchObject({
      state: "released",
      released: true,
    });
  }
  client.close();
});

test("selectModel applies bundled Neon XHigh and Codex 6.2 max defaults when present in catalog", () => {
  const neonBackend: AcpBackend = {
    thread: "t-neon",
    model: "gemini-4-neon",
    effort: "high",
    models: [
      {
        model: "gemini-4-neon",
        defaultReasoningEffort: "high",
        supportedReasoningEfforts: [
          { reasoningEffort: "low" },
          { reasoningEffort: "medium" },
          { reasoningEffort: "high" },
          { reasoningEffort: "xhigh" },
        ],
      },
      {
        model: "gemini-4-carbon",
        defaultReasoningEffort: "medium",
        supportedReasoningEfforts: [{ reasoningEffort: "medium" }, { reasoningEffort: "high" }],
      },
    ],
    call: async () => ({}),
    write: () => {},
    close: () => {},
  };
  expect(
    selectModel(neonBackend, {}, {}, false, preferredProviderSelection("antigravity", true)),
  ).toEqual({
    model: "gemini-4-neon",
    effort: "xhigh",
  });
  expect(
    selectModel(
      neonBackend,
      { effort: "medium" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-neon",
    effort: "medium",
  });
  expect(
    selectModel(
      neonBackend,
      { model: "gemini-4-carbon" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon",
    effort: "medium",
  });

  const codexBackend: AcpBackend = {
    thread: "t-codex",
    model: "gpt-6.1-sol",
    effort: "low",
    models: [
      {
        model: "gpt-6.1-sol",
        defaultReasoningEffort: "low",
        supportedReasoningEfforts: [{ reasoningEffort: "low" }, { reasoningEffort: "max" }],
      },
      {
        model: "gpt-6.2-sol",
        defaultReasoningEffort: "high",
        supportedReasoningEfforts: [
          { reasoningEffort: "low" },
          { reasoningEffort: "high" },
          { reasoningEffort: "max" },
        ],
      },
    ],
    call: async () => ({}),
    write: () => {},
    close: () => {},
  };
  expect(
    selectModel(codexBackend, {}, {}, true, preferredProviderSelection("codex", true)),
  ).toEqual({
    model: "gpt-6.2-sol",
    effort: "max",
  });

  const syntheticBackend: AcpBackend = {
    thread: "t-mock",
    model: "fixture-model",
    effort: "low",
    models: [
      {
        model: "fixture-model",
        defaultReasoningEffort: "low",
        supportedReasoningEfforts: [{ reasoningEffort: "low" }],
      },
    ],
    call: async () => ({}),
    write: () => {},
    close: () => {},
  };
  expect(
    selectModel(syntheticBackend, {}, {}, false, preferredProviderSelection("antigravity", true)),
  ).toEqual({
    model: "fixture-model",
    effort: "low",
  });
});

test("v2 auto policy runs target auto tier without linked worktree while preserving containment, writeLock, and non-escalation", async () => {
  const f = controlFixture(),
    client = await f.client();
  const parent = { machine: "h255", sessionId: "a".repeat(32), provider: "antigravity" };

  // 1. Antigravity auto child runs in plain non-Git workspace with tool_permission=turbo.
  const agy = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "antigravity",
        controlPlaneVersion: 2,
        delegation: {
          parent,
          policy: "auto",
          inheritedFromParent: true,
          role: "worker",
          label: "Turbo worker",
          writeLock: true,
        },
      },
    },
  });
  const agyId = string(agy.sessionId);
  expect(object(object(agy._meta).kite).delegation).toMatchObject({
    policy: "auto",
    inheritedFromParent: true,
    role: "worker",
    label: "Turbo worker",
  });
  await client.call("_kite/session/submit", { sessionId: agyId, prompt: f.prompt });
  expect(f.runs.get(agyId)?.params).toMatchObject({
    _kiteDelegationPolicy: "auto",
    sessionSettings: { tool_permission: "turbo" },
  });

  // 2. writeLock conflict check is still enforced for overlapping auto writers!
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { parent, policy: "auto", inheritedFromParent: true, writeLock: true },
        },
      },
    }),
  ).rejects.toThrow("workspace is occupied");
  f.finish(agyId);

  // 3. Codex auto child passes approvalPolicy="never" and auto-approves matching turn requests.
  const codex = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        controlPlaneVersion: 2,
        delegation: { parent, policy: "auto", inheritedFromParent: true },
      },
    },
  });
  const codexId = string(codex.sessionId);
  await client.call("_kite/session/submit", { sessionId: codexId, prompt: f.prompt });
  expect(f.runs.get(codexId)?.params).toMatchObject({ approvalPolicy: "never" });
  f.runs.get(codexId)?.send({
    id: "auto-approve-1",
    method: "item/commandExecution/requestApproval",
    params: { command: "bun test", cwd: f.root },
  });
  f.runs.get(codexId)?.send({
    id: "auto-question-1",
    method: "item/tool/requestUserInput",
    params: { questions: [{ id: "input", question: "Need input?" }] },
  });
  expect(f.writes.get(codexId)).toEqual([{ id: "auto-approve-1", result: { decision: "accept" } }]);
  expect(await client.call("_kite/session/status", { sessionId: codexId })).toMatchObject({
    state: "waiting_question",
    pendingInteraction: { kind: "question", question: "Need input?" },
  });
  f.finish(codexId);

  // 4. Ply auto child passes approval_mode="bypass" without requiring a linked worktree.
  const ply = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "ply",
        controlPlaneVersion: 2,
        delegation: { parent, policy: "auto", inheritedFromParent: true },
      },
    },
  });
  const plyId = string(ply.sessionId);
  await client.call("_kite/session/submit", { sessionId: plyId, prompt: f.prompt });
  expect(f.runs.get(plyId)?.params).toMatchObject({
    sessionSettings: { approval_mode: "bypass" },
  });
  f.finish(plyId);

  // 5. session/list exposes policy and inheritedFromParent metadata.
  const listed = await client.call("session/list", {
    _meta: { kite: { parentSessionId: parent.sessionId } },
  });
  const sessions = array(listed.sessions).map(object);
  const agyListed = sessions.find((row) => row.sessionId === agyId);
  expect(object(object(agyListed?._meta).kite)).toMatchObject({
    policy: "auto",
    inheritedFromParent: true,
    role: "worker",
    label: "Turbo worker",
  });

  // 6. Reject raw `auto` without inheritedFromParent+parent, and forged inheritedFromParent.
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { policy: "auto" },
        },
      },
    }),
  ).rejects.toThrow("inheritedFromParent");
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { parent, policy: "auto" },
        },
      },
    }),
  ).rejects.toThrow("inheritedFromParent");
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { policy: "auto", inheritedFromParent: true },
        },
      },
    }),
  ).rejects.toThrow("inheritedFromParent");
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { parent, policy: "strict", inheritedFromParent: true },
        },
      },
    }),
  ).rejects.toThrow("inheritedFromParent");

  // 7. Neither strict nor human_in_the_loop sessions can escalate to auto via submit().
  const strict = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        controlPlaneVersion: 2,
        delegation: { parent, policy: "strict" },
      },
    },
  });
  const strictId = string(strict.sessionId);
  await expect(
    client.call("_kite/session/submit", { sessionId: strictId, prompt: f.prompt, policy: "auto" }),
  ).rejects.toThrow("strict delegated session cannot escalate");

  const manual = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        controlPlaneVersion: 2,
        delegation: { parent, policy: "human_in_the_loop" },
      },
    },
  });
  const manualId = string(manual.sessionId);
  await expect(
    client.call("_kite/session/submit", { sessionId: manualId, prompt: f.prompt, policy: "auto" }),
  ).rejects.toThrow('cannot escalate to "auto"');

  // 8. Realpath containment still rejects symlink escapes under auto policy.
  const outside = directory();
  symlinkSync(outside, join(f.root, "auto-escape"));
  await expect(
    client.call("session/new", {
      cwd: join(f.root, "auto-escape"),
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { parent, policy: "auto", inheritedFromParent: true },
        },
      },
    }),
  ).rejects.toThrow();

  // 9. Verified standalone session (`spawnedBy`, no `parent`) supports inherited `auto`,
  // routes user questions to Kite client/Inbox instead of failing with -32601, rejects
  // `answer`/`decide` from the spawner, and exposes `spawnedBy` in `session/list`.
  const standalone = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        controlPlaneVersion: 2,
        delegation: {
          spawnedBy: parent,
          policy: "auto",
          inheritedFromParent: true,
          label: "Side investigation",
          writeLock: true,
        },
      },
    },
  });
  const standaloneId = string(standalone.sessionId);
  expect(object(object(standalone._meta).kite).delegation).toMatchObject({
    spawnedBy: parent,
    policy: "auto",
    inheritedFromParent: true,
    label: "Side investigation",
  });
  expect(object(object(standalone._meta).kite).delegation).not.toHaveProperty("parent");
  await client.call("_kite/session/submit", { sessionId: standaloneId, prompt: f.prompt });
  expect(f.runs.get(standaloneId)?.params).toMatchObject({ approvalPolicy: "never" });
  f.runs.get(standaloneId)?.send({
    id: "standalone-approve-1",
    method: "item/commandExecution/requestApproval",
    params: { command: "bun test", cwd: f.root },
  });
  f.runs.get(standaloneId)?.send({
    id: "standalone-question-1",
    method: "item/tool/requestUserInput",
    params: { questions: [{ id: "scope", question: "Investigate prod logs too?" }] },
  });
  // Tool approval auto-accepts; question is NOT rejected with -32601 and awaits Kite client/user.
  expect(f.writes.get(standaloneId)).toEqual([
    { id: "standalone-approve-1", result: { decision: "accept" } },
  ]);
  expect(await client.call("_kite/session/status", { sessionId: standaloneId })).toMatchObject({
    state: "waiting_question",
    pendingInteraction: {
      kind: "question",
      id: "standalone-question-1",
      question: "Investigate prod logs too?",
    },
  });
  // Spawner is NOT a direct parent and cannot call answer/decide on a standalone session.
  await expect(
    client.call("_kite/session/answer", {
      sessionId: standaloneId,
      parent,
      questionId: "standalone-question-1",
      answers: ["yes"],
    }),
  ).rejects.toThrow("immediate parent");
  f.runs.get(standaloneId)?.send({
    method: "serverRequest/resolved",
    params: { requestId: "standalone-question-1" },
  });
  expect((await client.call("_kite/session/status", { sessionId: standaloneId })).state).toBe(
    "working",
  );
  f.finish(standaloneId);

  const standaloneListed = array(
    (await client.call("session/list", { _meta: { kite: {} } })).sessions,
  )
    .map(object)
    .find((row) => row.sessionId === standaloneId);
  expect(object(object(standaloneListed?._meta).kite)).toMatchObject({
    parent: null,
    spawnedBy: parent,
    policy: "auto",
    inheritedFromParent: true,
    label: "Side investigation",
  });
  // Filtering by parentSessionId must NOT include standalone sessions that only set spawnedBy.
  const childOnly = array(
    (await client.call("session/list", { _meta: { kite: { parentSessionId: parent.sessionId } } }))
      .sessions,
  ).map(object);
  expect(childOnly.some((row) => row.sessionId === standaloneId)).toBe(false);

  // 10. B-3 regression: if a human UI downgrade completes AFTER submit() initially reads `auto`
  //     and BEFORE turn/start is dispatched, BOTH default-inherited and explicit `policy: "auto"`
  //     submissions MUST reject without sending turn/start or keeping stale `auto`.
  let downgradeDuringConnect = false;
  const raceFixture = controlFixture({
    onBackendConnect(rec) {
      if (downgradeDuringConnect) {
        downgradeDuringConnect = false;
        rec.delegation = {
          policy: "human_in_the_loop",
          ...(rec.delegation?.spawnedBy ? { spawnedBy: rec.delegation.spawnedBy } : {}),
        };
      }
    },
  });
  const raceClient = await raceFixture.client();
  const raceStandalone = await raceClient.call("session/new", {
    cwd: raceFixture.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "codex",
        controlPlaneVersion: 2,
        delegation: {
          spawnedBy: parent,
          policy: "auto",
          inheritedFromParent: true,
        },
      },
    },
  });
  const raceId = string(raceStandalone.sessionId);
  // (a) Default inherited (policy omitted): downgraded mid-connect -> must reject, 0 runs.
  downgradeDuringConnect = true;
  await expect(
    raceClient.call("_kite/session/submit", { sessionId: raceId, prompt: raceFixture.prompt }),
  ).rejects.toThrow("session delegation policy changed before submission");
  expect(raceFixture.runs.has(raceId)).toBe(false);
  expect(raceFixture.records.find((r) => r.id === raceId)?.delegation?.policy).toBe(
    "human_in_the_loop",
  );
  // (b) Explicit `policy: "auto"`: reset to auto, then downgrade mid-connect -> must reject, 0 runs.
  const raceRec = raceFixture.records.find((r) => r.id === raceId);
  if (raceRec) {
    raceRec.delegation = { policy: "auto", inheritedFromParent: true, spawnedBy: parent };
  }
  downgradeDuringConnect = true;
  await expect(
    raceClient.call("_kite/session/submit", {
      sessionId: raceId,
      policy: "auto",
      prompt: raceFixture.prompt,
    }),
  ).rejects.toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');
  expect(raceFixture.runs.has(raceId)).toBe(false);
  expect(raceFixture.records.find((r) => r.id === raceId)?.delegation?.policy).toBe(
    "human_in_the_loop",
  );
  // (c) PR #97 B-1: subsequent ordinary (non-auto) ACP submit on the downgraded human_in_the_loop
  //     Codex session MUST explicitly send approvalPolicy: "on-request" (never omit it).
  await raceClient.call("_kite/session/submit", {
    sessionId: raceId,
    prompt: raceFixture.prompt,
  });
  expect(raceFixture.runs.get(raceId)?.params).toMatchObject({ approvalPolicy: "on-request" });
  raceFixture.finish(raceId);

  // 10b. N-1 regression: cancellation arriving DURING the post-connect executableRecord()
  //      catalog re-check MUST abort BEFORE calling turn/start (0 runs started).
  let cancelAfterConnect = false;
  let cancelSessionId = "";
  let delayedClientRef: Awaited<ReturnType<typeof raceFixture.client>> | undefined;
  const delayedCancelFixture = controlFixture({
    onBackendConnect(rec) {
      if (rec.id === cancelSessionId) cancelAfterConnect = true;
    },
    async onList() {
      if (cancelAfterConnect) {
        cancelAfterConnect = false;
        await delayedClientRef?.call("session/cancel", { sessionId: cancelSessionId });
      }
    },
  });
  const delayedClient = await delayedCancelFixture.client();
  delayedClientRef = delayedClient;
  const delayedCreated = await delayedClient.call("session/new", {
    cwd: delayedCancelFixture.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "antigravity",
        controlPlaneVersion: 2,
        delegation: {
          parent,
          policy: "auto",
          inheritedFromParent: true,
        },
      },
    },
  });
  cancelSessionId = string(delayedCreated.sessionId);
  await expect(
    delayedClient.call("_kite/session/submit", {
      sessionId: cancelSessionId,
      prompt: delayedCancelFixture.prompt,
    }),
  ).rejects.toThrow("submission cancelled before delivery");
  expect(delayedCancelFixture.runs.has(cancelSessionId)).toBe(false);

  // 11. Reject mutually exclusive parent + spawnedBy.
  await expect(
    client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "codex",
          controlPlaneVersion: 2,
          delegation: { parent, spawnedBy: parent, policy: "human_in_the_loop" },
        },
      },
    }),
  ).rejects.toThrow("mutually exclusive");

  // 11. After human downgrade of a standalone auto session to human_in_the_loop,
  // ACP submit MUST refuse restoring policy="auto".
  const downgradedStandalone = f.records.find((row) => row.id === standaloneId);
  expect(downgradedStandalone?.delegation?.policy).toBe("auto");
  if (downgradedStandalone?.delegation) {
    downgradedStandalone.delegation.policy = "human_in_the_loop";
    delete downgradedStandalone.delegation.inheritedFromParent;
  }
  await expect(
    client.call("_kite/session/submit", {
      sessionId: standaloneId,
      prompt: f.prompt,
      policy: "auto",
    }),
  ).rejects.toThrow('cannot escalate to "auto"');

  client.close();
});

test("acpTurnSettings distinguishes auto vs isolated_auto for Antigravity, Ply, and Codex", () => {
  const agyDefault = [
    {
      id: "tool_permission",
      currentValue: "default",
      options: [{ value: "default" }, { value: "turbo" }],
    },
  ];
  expect(acpTurnSettings("antigravity", agyDefault, "auto")).toEqual({
    tool_permission: "turbo",
  });
  expect(() => acpTurnSettings("antigravity", agyDefault, "isolated_auto")).toThrow(
    "isolated automatic",
  );
  expect(acpTurnSettings("antigravity", agyDefault, "human_in_the_loop")).toEqual({
    tool_permission: "default",
  });

  expect(acpTurnSettings("pi", agyDefault, "auto")).toEqual({
    tool_permission: "turbo",
  });
  expect(() => acpTurnSettings("pi", agyDefault, "isolated_auto")).toThrow("isolated automatic");
  expect(acpTurnSettings("pi", agyDefault, "human_in_the_loop")).toEqual({
    tool_permission: "default",
  });
  expect(
    acpTurnSettings(
      "pi",
      [
        {
          id: "tool_permission",
          currentValue: "turbo",
          options: [{ value: "default" }, { value: "turbo" }],
        },
      ],
      "isolated_auto",
    ),
  ).toEqual({ tool_permission: "turbo" });

  const plyAuto = [
    {
      id: "approval_mode",
      currentValue: "ask",
      options: [{ value: "ask" }, { value: "auto" }],
    },
  ];
  expect(acpTurnSettings("ply", plyAuto, "auto")).toEqual({ approval_mode: "auto" });
  expect(() => acpTurnSettings("ply", plyAuto, "isolated_auto")).toThrow("isolated automatic");

  expect(acpTurnSettings("codex", undefined, "auto")).toBeUndefined();
  expect(() => acpTurnSettings("codex", undefined, "isolated_auto")).toThrow("isolated automatic");
});

test("selectModel resolves combined model-effort variants and rejects conflicting or unsupported efforts", () => {
  const agyBackend: AcpBackend = {
    thread: "t-agy",
    model: "gemini-4-neon",
    effort: "xhigh",
    models: [
      {
        model: "gemini-4-neon",
        defaultReasoningEffort: "xhigh",
        supportedReasoningEfforts: [
          { reasoningEffort: "low" },
          { reasoningEffort: "medium" },
          { reasoningEffort: "high" },
          { reasoningEffort: "xhigh" },
        ],
      },
      {
        model: "gemini-4-carbon",
        defaultReasoningEffort: "medium",
        supportedReasoningEfforts: [
          { reasoningEffort: "low" },
          { reasoningEffort: "medium" },
          { reasoningEffort: "high" },
        ],
      },
      {
        model: "gemini-4-carbon-pro",
        defaultReasoningEffort: "high",
        supportedReasoningEfforts: [{ reasoningEffort: "high" }],
      },
    ],
    call: async () => ({}),
    write: () => {},
    close: () => {},
  };

  expect(
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-medium" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon",
    effort: "medium",
  });
  expect(
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-medium", effort: "medium" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon",
    effort: "medium",
  });
  expect(() =>
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-medium", effort: "high" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toThrow("conflicts with model variant");
  expect(
    selectModel(
      agyBackend,
      { model: "gemini-4-neon", effort: "xhigh" },
      { model: "gemini-4-carbon-medium" },
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon",
    effort: "medium",
  });
  expect(
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-medium" },
      { effort: "high" },
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon",
    effort: "high",
  });
  expect(() =>
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-xhigh" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toThrow("model unavailable");
  // Exact catalog match wins over prefix-splitting.
  expect(
    selectModel(
      agyBackend,
      { model: "gemini-4-carbon-pro" },
      {},
      false,
      preferredProviderSelection("antigravity", true),
    ),
  ).toEqual({
    model: "gemini-4-carbon-pro",
    effort: "high",
  });
});

test("v2 spawn resolves combined model-effort variants and discards unborn sessions on failure", async () => {
  const parent = { machine: "mini", sessionId: "b".repeat(32), provider: "antigravity" };
  const f = controlFixture(),
    client = await f.client();

  // Combined variant model-effort spawns cleanly and persists normalized selection.
  const ok = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: {
      kite: {
        provider: "antigravity",
        controlPlaneVersion: 2,
        model: "fixture-low",
        delegation: { parent, policy: "human_in_the_loop", label: "review-ok" },
      },
    },
  });
  const okId = string(ok.sessionId);
  expect(object(object(ok._meta).kite)).toMatchObject({
    model: "fixture",
    effort: "low",
  });
  expect(f.records.find((r) => r.id === okId)?.acp_selection).toEqual({
    model: "fixture",
    effort: "low",
  });

  // Invalid model fails cleanly without leaving a ghost/archived subtask record.
  let modelErr = "";
  try {
    await client.call("session/new", {
      cwd: f.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "antigravity",
          controlPlaneVersion: 2,
          model: "nonexistent-model",
          delegation: { parent, policy: "human_in_the_loop", label: "review-bad" },
        },
      },
    });
  } catch (error) {
    modelErr = error instanceof Error ? error.message : String(error);
  }
  expect(modelErr).toBe("model unavailable");
  expect(f.records.map((r) => r.id)).toEqual([okId]);
  const listed = await client.call("session/list", {
    _meta: { kite: { parentSessionId: parent.sessionId, includeArchived: true } },
  });
  expect(array(listed.sessions).map((s) => object(s).sessionId)).toEqual([okId]);
  client.close();

  // Connect failure also removes the unborn record instead of leaving an unarchived ghost.
  const fConnect = controlFixture({ failConnect: () => new Error("startup exploded") }),
    connectClient = await fConnect.client();
  await expect(
    connectClient.call("session/new", {
      cwd: fConnect.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "antigravity",
          controlPlaneVersion: 2,
          delegation: { parent, policy: "human_in_the_loop", label: "review-crash" },
        },
      },
    }),
  ).rejects.toThrow(/^startup exploded$/);
  expect(fConnect.records).toEqual([]);
  connectClient.close();

  // When discard fails, retain a discoverable archived record and report its session ID.
  const fKeep = controlFixture({
      discard: async () => {
        throw new Error("teardown unverified");
      },
    }),
    keepClient = await fKeep.client();
  let keepErr = "";
  try {
    await keepClient.call("session/new", {
      cwd: fKeep.root,
      mcpServers: [],
      _meta: {
        kite: {
          provider: "antigravity",
          controlPlaneVersion: 2,
          model: "nonexistent-model",
          delegation: { parent, policy: "human_in_the_loop", label: "review-keep" },
        },
      },
    });
  } catch (error) {
    keepErr = error instanceof Error ? error.message : String(error);
  }
  expect(fKeep.records.length).toBe(1);
  expect(fKeep.records[0]?.archived).toBe(true);
  expect(keepErr).toBe(`model unavailable; remote session: ${fKeep.records[0]?.id}`);
  keepClient.close();
});

test("v2 spawn failure removes the unborn record from the on-disk catalog", async () => {
  const homeDir = directory();
  const workspace = directory();
  const previousHome = process.env.HOME;
  process.env.HOME = homeDir;
  try {
    const connector = kiteAcpConnector({
      machine: "disk-fixture",
      terminalPath: "unused",
      workspaces: [workspace],
      defaultProvider: "antigravity",
      stateDirectory: workspace,
      humanAvailable: async () => true,
      async backend(record) {
        return {
          thread: `thread-${record.id}`,
          model: "gemini-4-neon",
          effort: "xhigh",
          settings: antigravitySettings,
          models: [
            {
              model: "gemini-4-neon",
              defaultReasoningEffort: "xhigh",
              supportedReasoningEfforts: [{ reasoningEffort: "xhigh" }],
            },
          ],
          call: async () => ({}),
          write: () => {},
          close: () => {},
        };
      },
    });
    const outputs = new Map<string | number, RpcMessage>();
    const agent = connector((message) => {
      if (typeof message.id === "number") outputs.set(message.id, message);
    });
    await agent.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } });
    const parent = { machine: "disk-fixture", sessionId: "c".repeat(32), provider: "antigravity" };
    await agent.receive({
      id: 2,
      method: "session/new",
      params: {
        cwd: workspace,
        mcpServers: [],
        _meta: {
          kite: {
            provider: "antigravity",
            controlPlaneVersion: 2,
            model: "bogus-model",
            delegation: { parent, policy: "human_in_the_loop", label: "pr-review-failed" },
          },
        },
      },
    });
    expect(outputs.get(2)?.error?.message).toBe("model unavailable");
    expect((await catalogRead()).sessions).toEqual([]);
    await agent.receive({
      id: 3,
      method: "session/list",
      params: { _meta: { kite: { parentSessionId: parent.sessionId, includeArchived: true } } },
    });
    expect(array(object(outputs.get(3)?.result).sessions)).toEqual([]);
    agent.close();
  } finally {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
  }
});

test("only the immediate parent answers an exact outstanding native form, never an approval", async () => {
  const f = controlFixture(),
    author = await f.client(),
    parent = { machine: "caller", sessionId: "parent", provider: "codex" };
  const sessionId = string(
    (
      await author.call("session/new", {
        cwd: f.root,
        mcpServers: [],
        _meta: {
          kite: {
            provider: "codex",
            controlPlaneVersion: 2,
            delegation: { parent, policy: "human_in_the_loop" },
          },
        },
      })
    ).sessionId,
  );
  const submission = author.call("_kite/session/submit", {
    sessionId,
    prompt: f.prompt,
    waitMs: 30_000,
  });
  await until(() => f.runs.has(sessionId));
  const client = await f.client();
  const run = f.runs.get(sessionId);
  const ask = () =>
    run?.send({
      id: 17,
      method: "item/tool/requestUserInput",
      params: {
        questions: [
          { id: "env", question: "Target?", options: [{ label: "local" }, { label: "staging" }] },
          {
            id: "tasks",
            question: "Tests?",
            isMultiSelect: true,
            options: [{ label: "UI" }, { label: "unit" }],
          },
        ],
      },
    });
  ask();
  expect(await submission).toMatchObject({
    state: "waiting_question",
    pendingInteraction: { kind: "question" },
  });
  author.close();
  const ready = await client.call("_kite/session/wait_any", {
    sessionIds: [sessionId],
    timeoutMs: 0,
  });
  const pending = object(object(array(ready.sessions)[0]).pendingInteraction);
  expect(pending).toMatchObject({
    kind: "question",
    id: "17",
    questions: [
      { id: "env", question: "Target?", options: ["local", "staging"] },
      { id: "tasks", multiSelect: true },
    ],
  });
  const answer = {
    sessionId,
    parent,
    questionId: string(pending.questionId),
    answers: ["local", "UI\nunit"],
  };
  const send = (extra: Record<string, Json> = {}) =>
    client.call("_kite/session/answer", { ...answer, ...extra });
  await expect(send({ parent: { ...parent, machine: "sibling" } })).rejects.toThrow(
    "immediate parent",
  );
  await expect(send({ parent: { ...parent, sessionId: "grandparent" } })).rejects.toThrow(
    "immediate parent",
  );
  await expect(send({ answers: ["local"] })).rejects.toThrow("every question");
  await expect(send({ answers: ["prod", "UI"] })).rejects.toThrow("offered option");
  run?.send({
    id: "permission",
    method: "item/commandExecution/requestApproval",
    params: { command: "bun test" },
  });
  await expect(send()).rejects.toThrow("not answerable");
  expect(f.writes.get(sessionId)).toEqual([]);
  run?.send({ method: "serverRequest/resolved", params: { requestId: "permission" } });
  expect(await send()).toMatchObject({ answered: true });
  expect(f.writes.get(sessionId)).toEqual([
    {
      id: 17,
      result: { answers: { env: { answers: ["local"] }, tasks: { answers: ["UI\nunit"] } } },
    },
  ]);
  expect((await client.call("_kite/session/status", { sessionId })).state).toBe("working");
  ask();
  await expect(send()).rejects.toThrow("expired");
  expect(f.writes.get(sessionId)?.length).toBe(1);
  f.finish(sessionId);
  client.close();
});

test("async child questions are answered on the live turn or continued once after completion", async () => {
  const f = controlFixture(),
    client = await f.client(),
    parent = { machine: "caller", sessionId: "parent" };
  const sessionId = string(
    (
      await client.call("session/new", {
        cwd: f.root,
        mcpServers: [],
        _meta: {
          kite: {
            provider: "antigravity",
            controlPlaneVersion: 2,
            delegation: { parent, policy: "strict" },
          },
        },
      })
    ).sessionId,
  );
  const started = await client.call("_kite/session/submit", { sessionId, prompt: f.prompt });
  const run = f.runs.get(sessionId);
  const ask = (id: string, providerTool: string) =>
    run?.send({
      method: "item/completed",
      params: {
        item: {
          type: "agentMessage",
          delivery: "async",
          providerTool,
          id,
          questions: [{ title: "Which?", options: ["A", "B"] }],
        },
      },
    });
  const status = () => client.call("_kite/session/status", { sessionId });
  const answer = (questionId: Json | undefined) =>
    client.call("_kite/session/answer", { parent, sessionId, questionId, answers: ["A"] });
  ask("resolved", "ask_question");
  run?.send({
    method: "item/completed",
    params: { item: { type: "commandExecution", id: "resolved" } },
  });
  expect((await status()).state).toBe("working");
  ask("call-1", "ask_question");
  const live = object((await status()).pendingInteraction);
  await answer(live.questionId);
  expect(f.steers).toHaveLength(1);
  expect(f.steers[0]).toMatchObject({ expectedTurnId: started.turnId });
  expect(string(object(array(object(f.steers[0]).input)[0]).text)).toContain(
    JSON.stringify(JSON.stringify(["ask_question", "call-1", 0])),
  );
  ask("call-1", "ask_question");
  expect((await status()).state).toBe("working");
  await expect(answer(live.questionId)).rejects.toThrow("expired");
  ask("call-2", "request_user_input_async");
  f.finish(sessionId);
  const waiting = await status();
  expect(waiting.state).toBe("waiting_question");
  expect(await client.call("_kite/session/release", { sessionId })).toMatchObject({
    released: false,
    reason: "pending_question",
  });
  const saved = object(waiting.pendingInteraction);
  expect(saved.question).toBe("Which?");
  const next = await answer(saved.questionId);
  expect(next.turnId).not.toBe(started.turnId);
  expect(next.state).toBe("working");
  expect(string(object(array(object(f.runs.get(sessionId)?.params).input)[0]).text)).toContain(
    JSON.stringify(JSON.stringify(["request_user_input_async", "call-2", 0])),
  );
  await expect(answer(saved.questionId)).rejects.toThrow("expired");
  f.finish(sessionId);
  expect((await status()).state).toBe("idle");
  await expect(answer(saved.questionId)).rejects.toThrow("expired");
  client.close();
});

test("nested reviews need no human endpoint and only the immediate parent relays a decision", async () => {
  const f = controlFixture({ humanAvailable: false }),
    client = await f.client();
  const caller = (sessionId: string) => ({ machine: "fixture", sessionId, provider: "codex" });
  const start = async (parent?: ReturnType<typeof caller>) => {
    const sessionId = string(
      (
        await client.call("session/new", {
          cwd: f.root,
          mcpServers: [],
          _meta: {
            kite: {
              provider: "codex",
              controlPlaneVersion: 2,
              delegation: { parent, policy: "human_in_the_loop" },
            },
          },
        })
      ).sessionId,
    );
    await client.call("_kite/session/submit", { sessionId, prompt: f.prompt });
    return sessionId;
  };
  await expect(start()).rejects.toThrow("reachable Kite host");
  const root = caller("root"),
    middle = await start(root),
    leaf = await start(caller(middle));
  const status = (sessionId: string) => client.call("_kite/session/status", { sessionId });
  const request = (decisions: string[]) =>
    f.runs.get(leaf)?.send({
      id: 42,
      method: "item/commandExecution/requestApproval",
      params: {
        command: "bun test",
        cwd: f.root,
        availableDecisions: decisions,
        toolInput: { scope: "unit" },
      },
    });
  request(["accept", "decline"]);
  const approval = object((await status(leaf)).pendingInteraction);
  expect(approval).toMatchObject({
    kind: "approval",
    details: { command: "bun test", cwd: f.root, toolInput: { scope: "unit" } },
  });
  expect((await status(middle)).state).toBe("working");
  const decide = (
    parent: ReturnType<typeof caller>,
    approvalId: Json | undefined,
    decision: string,
  ) => client.call("_kite/session/decide", { sessionId: leaf, parent, approvalId, decision });
  await expect(decide(root, approval.approvalId, "accept")).rejects.toThrow("immediate parent");
  await expect(decide(caller(middle), approval.approvalId, "acceptForSession")).rejects.toThrow(
    "not offered",
  );
  expect(f.writes.get(leaf)).toEqual([]);
  // The middle session asks its own clarification, then relays the answer.
  f.runs.get(middle)?.send({
    id: "clarify",
    method: "item/tool/requestUserInput",
    params: { questions: [{ id: "scope", question: "Are unit tests in scope?" }] },
  });
  const form = object((await status(middle)).pendingInteraction);
  expect(form.kind).toBe("question");
  await client.call("_kite/session/answer", {
    sessionId: middle,
    parent: root,
    questionId: form.questionId,
    answers: ["yes"],
  });
  expect(f.writes.get(middle)).toEqual([
    { id: "clarify", result: { answers: { scope: { answers: ["yes"] } } } },
  ]);
  expect(f.writes.get(leaf)).toEqual([]);
  expect(await decide(caller(middle), approval.approvalId, "accept")).toMatchObject({
    decided: true,
  });
  expect((await status(leaf)).state).toBe("working");
  request(["decline"]);
  const next = object((await status(leaf)).pendingInteraction);
  await expect(decide(caller(middle), approval.approvalId, "accept")).rejects.toThrow("expired");
  await expect(decide(caller(middle), next.approvalId, "accept")).rejects.toThrow("not offered");
  await decide(caller(middle), next.approvalId, "decline");
  expect(f.writes.get(leaf)).toEqual([
    { id: 42, result: { decision: "accept" } },
    { id: 42, result: { decision: "decline" } },
  ]);
  f.finish(leaf);
  f.finish(middle);
  client.close();
});

test("read-only observation exposes non-workspace and deleted-worktree sessions while writes stay confined", async () => {
  const f = controlFixture();
  const outside = directory();
  const removedWorktree = join(f.root, "removed-worktree");
  mkdirSync(removedWorktree);
  rmSync(removedWorktree, { recursive: true, force: true });

  const inWsId = "1".repeat(32);
  const homeId = "2".repeat(32);
  const deletedWtId = "3".repeat(32);
  const claudeId = "4".repeat(32);
  const missingId = "5".repeat(32);

  const inWsRecord: SessionRecord = {
    id: inWsId,
    provider: "antigravity",
    title: "Older workspace task",
    preview: "completed in workspace",
    cwd: f.root,
    archived: false,
    created_ms: 1000,
    updated_ms: 1000,
    reference: null,
  };
  const homeRecord: SessionRecord = {
    id: homeId,
    provider: "antigravity",
    title: "Continue MCAP #792 on mini",
    preview: "04:30 interrupted and recovered",
    cwd: outside,
    archived: true,
    created_ms: 2000,
    updated_ms: 3000,
    reference: null,
  };
  const deletedWtRecord: SessionRecord = {
    id: deletedWtId,
    provider: "codex",
    title: "Finished linked worktree review",
    preview: "merged PR #776",
    cwd: removedWorktree,
    archived: true,
    created_ms: 1500,
    updated_ms: 2000,
    reference: null,
  };
  const claudeRecord: SessionRecord = {
    id: claudeId,
    provider: "claude",
    title: "Unsupported provider row",
    preview: "ignored",
    cwd: f.root,
    archived: false,
    created_ms: 4000,
    updated_ms: 4000,
    reference: null,
  };
  f.records.push(inWsRecord, homeRecord, deletedWtRecord, claudeRecord);

  saveTurn(
    homeRecord,
    {
      turnId: "turn-home",
      user: "Check MCAP #792 status",
      reply: "All lanes are green.",
      tools: [],
      stopReason: "end_turn",
      lastTurnStatus: "completed",
      truncated: false,
      updatedAt: "2026-12-15T02:57:00.000Z",
    },
    f.root,
  );
  saveTurn(
    deletedWtRecord,
    {
      turnId: "turn-wt",
      reply: "Worktree review passed.",
      tools: [],
      stopReason: "end_turn",
      lastTurnStatus: "completed",
      truncated: false,
      updatedAt: "2026-12-15T02:00:00.000Z",
    },
    f.root,
  );

  const client = await f.client();

  // initialize advertises configured workspaces for callers.
  const probeOutputs: RpcMessage[] = [];
  const probeAgent = kiteAcpConnector({
    machine: "fixture",
    workspaces: [f.root],
    terminalPath: "none",
    defaultProvider: "codex",
    repository: { list: async () => f.records, create: async () => inWsRecord },
  })((msg) => probeOutputs.push(msg));
  await probeAgent.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } });
  const initMeta = object(object(object(probeOutputs[0]?.result)._meta).kite);
  expect(array(initMeta.workspaces)).toEqual([f.root]);
  probeAgent.close();

  // session/list returns newest-first with preview, inWorkspace, and cwdExists flags.
  const listedAll = await client.call("session/list", {
    _meta: { kite: { includeArchived: true } },
  });
  const sessions = array(listedAll.sessions).map(object);
  expect(sessions.map((s) => s.sessionId)).toEqual([homeId, deletedWtId, inWsId]);
  expect(object(object(sessions[0]?._meta).kite)).toMatchObject({
    inWorkspace: false,
    cwdExists: true,
    preview: "04:30 interrupted and recovered",
    archived: true,
  });
  expect(object(object(sessions[1]?._meta).kite)).toMatchObject({
    inWorkspace: false,
    cwdExists: false,
    preview: "merged PR #776",
    archived: true,
  });
  expect(object(object(sessions[2]?._meta).kite)).toMatchObject({
    inWorkspace: true,
    cwdExists: true,
    preview: "completed in workspace",
    archived: false,
  });

  // query filters case-insensitively across title, preview, cwd, label, role, and ID.
  const byQuery = await client.call("session/list", {
    _meta: { kite: { includeArchived: true, query: "mcap #792" } },
  });
  expect(array(byQuery.sessions).map((s) => object(s).sessionId)).toEqual([homeId]);
  const byPreview = await client.call("session/list", {
    _meta: { kite: { includeArchived: true, query: "PR #776" } },
  });
  expect(array(byPreview.sessions).map((s) => object(s).sessionId)).toEqual([deletedWtId]);

  // Read-only status, read, and wait_any succeed on both non-workspace and deleted-worktree sessions.
  expect(await client.call("_kite/session/status", { sessionId: homeId })).toMatchObject({
    sessionId: homeId,
    cwd: outside,
    inWorkspace: false,
    cwdExists: true,
  });
  expect(await client.call("_kite/session/read", { sessionId: homeId })).toMatchObject({
    sessionId: homeId,
    turnId: "turn-home",
    user: "Check MCAP #792 status",
    reply: "All lanes are green.",
  });
  expect(await client.call("_kite/session/read", { sessionId: deletedWtId })).toMatchObject({
    sessionId: deletedWtId,
    turnId: "turn-wt",
    reply: "Worktree review passed.",
  });
  expect(
    await client.call("_kite/session/wait_any", {
      sessionIds: [homeId, deletedWtId],
      timeoutMs: 1000,
    }),
  ).toMatchObject({ timedOut: false });

  // Writes and execution remain strictly confined to configured workspaces with actionable errors.
  await expect(
    client.call("session/new", {
      cwd: outside,
      mcpServers: [],
      _meta: { kite: { provider: "codex", controlPlaneVersion: 2 } },
    }),
  ).rejects.toThrow(`outside configured workspaces (allowed roots: ${f.root})`);
  await expect(
    client.call("_kite/session/submit", { sessionId: homeId, prompt: f.prompt }),
  ).rejects.toThrow(`outside configured workspaces: ${outside}`);
  await expect(
    client.call("_kite/session/submit", { sessionId: deletedWtId, prompt: f.prompt }),
  ).rejects.toThrow("does not exist");
  await expect(client.call("_kite/session/release", { sessionId: homeId })).rejects.toThrow(
    "outside configured workspaces",
  );
  // Releasing a deleted-worktree session that lived inside configured roots is allowed.
  expect(await client.call("_kite/session/release", { sessionId: deletedWtId })).toMatchObject({
    sessionId: deletedWtId,
    released: true,
  });

  // Clear error messages distinguish missing sessions and unsupported providers.
  await expect(client.call("_kite/session/read", { sessionId: missingId })).rejects.toThrow(
    "session not found",
  );
  await expect(client.call("_kite/session/read", { sessionId: claudeId })).rejects.toThrow(
    'provider "claude" is not supported by ACP',
  );

  client.close();
});

test("read recovers live in-progress turns, crashed/incomplete turns, and bounded multi-turn recentTurns", async () => {
  // 1. Live gateway-owned in-progress turn returns partial reply & tools instead of empty shell.
  const f = controlFixture();
  const client = await f.client();
  const created = await client.call("session/new", {
    cwd: f.root,
    mcpServers: [],
    _meta: { kite: { provider: "codex", controlPlaneVersion: 2 } },
  });
  const id = string(created.sessionId);
  const first = await client.call("_kite/session/submit", {
    sessionId: id,
    prompt: [{ type: "text", text: "First turn request" }],
  });
  const run1 = f.runs.get(id);
  run1?.send({
    method: "item/agentMessage/delta",
    params: { itemId: "m1", delta: "Working on step 1..." },
  });
  run1?.send({
    method: "item/completed",
    params: {
      item: {
        id: "t1",
        type: "commandExecution",
        command: "cargo test",
        exitCode: 0,
        aggregatedOutput: "ok 12 tests",
      },
    },
  });
  const liveRead = await client.call("_kite/session/read", { sessionId: id });
  expect(liveRead).toMatchObject({
    sessionId: id,
    turnId: first.turnId,
    state: "working",
    completed: false,
    stopReason: "in_progress",
    lastTurnStatus: "in_progress",
    user: "First turn request",
    reply: "Working on step 1...",
  });
  expect(array(liveRead.tools)[0]).toMatchObject({
    command: "cargo test",
    status: "completed",
    output: "ok 12 tests",
  });
  f.finish(id);

  // Start a second turn and verify recentTurns merges completed + live turns chronologically.
  const second = await client.call("_kite/session/submit", {
    sessionId: id,
    prompt: [{ type: "text", text: "Second turn request" }],
  });
  f.runs.get(id)?.send({
    method: "item/agentMessage/delta",
    params: { itemId: "m2", delta: "Second turn partial progress" },
  });
  const multi = await client.call("_kite/session/read", { sessionId: id, recentTurns: 4 });
  expect(multi).toMatchObject({
    sessionId: id,
    state: "working",
    completed: false,
    turnId: second.turnId,
  });
  const multiTurns = array(multi.turns).map(object);
  expect(multiTurns).toHaveLength(2);
  expect(multiTurns[0]).toMatchObject({
    turnId: first.turnId,
    completed: true,
    user: "First turn request",
    reply: "Working on step 1...",
  });
  expect(multiTurns[1]).toMatchObject({
    turnId: second.turnId,
    completed: false,
    status: "in_progress",
    user: "Second turn request",
    reply: "Second turn partial progress",
  });

  // Invalid recentTurns parameters are rejected.
  await expect(
    client.call("_kite/session/read", { sessionId: id, turnId: first.turnId, recentTurns: 2 }),
  ).rejects.toThrow("cannot be combined");
  await expect(
    client.call("_kite/session/read", { sessionId: id, recentTurns: 0 }),
  ).rejects.toThrow("limit");
  await expect(
    client.call("_kite/session/read", { sessionId: id, recentTurns: 17 }),
  ).rejects.toThrow("limit");

  f.finish(id);
  client.close();

  // 2. Native history recovery: crashed managed harness turn (missing task_complete) + Codex custom tools.
  const homeDir = directory();
  const previousHome = process.env.HOME;
  const previousCodexHome = process.env.CODEX_HOME;
  process.env.HOME = homeDir;
  process.env.CODEX_HOME = join(homeDir, ".codex");
  try {
    const thread = "67969c63-78df-a349-afe7-21a97706ead9";
    const hdir = join(homeDir, ".local/state/kite/harnesses", thread);
    mkdirSync(hdir, { recursive: true });
    writeFileSync(
      join(hdir, "history.jsonl"),
      `${[
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "turn-1" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "Fix MCAP #792" }],
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "function_call",
            call_id: "c1",
            name: "run_command",
            arguments: JSON.stringify({ command: "cargo test -p mcap" }),
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "function_call_output",
            call_id: "c1",
            exitCode: 0,
            output: "all 42 tests passed",
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "PR #792 pushed and CI green." }],
          },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_complete", turn_id: "turn-1" },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "turn-2-crashed" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "Deploy STG lane and verify" }],
          },
        }),
        JSON.stringify({
          id: "msg-crash",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "STG lane updated; starting 7 acceptance cases..." }],
          },
        }),
      ].join("\n")}\n`,
    );
    const crashedRecord: SessionRecord = {
      id: "7".repeat(32),
      provider: "antigravity",
      title: "MCAP #792",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: thread },
    };

    // Single-turn recovery with includeIncomplete returns the crashed trailing turn with output.
    const crashed = historyTurn(crashedRecord, undefined, {
      includeIncomplete: true,
      incompleteStatus: "interrupted",
    });
    expect(crashed).toMatchObject({
      turnId: "turn-2-crashed",
      completed: false,
      lastTurnStatus: "interrupted",
      stopReason: "cancelled",
      user: "Deploy STG lane and verify",
      reply: "STG lane updated; starting 7 acceptance cases...",
    });

    // Multi-turn recovery returns both completed turn-1 (with tools) and crashed turn-2 in order.
    const historyList = historyRecentTurns(crashedRecord, 5, {
      includeIncomplete: true,
      incompleteStatus: "interrupted",
    });
    expect(historyList).toHaveLength(2);
    expect(historyList[0]).toMatchObject({
      turnId: "turn-1",
      completed: true,
      user: "Fix MCAP #792",
      reply: "PR #792 pushed and CI green.",
    });
    expect(historyList[0]?.tools[0]).toMatchObject({
      command: "cargo test -p mcap",
      status: "completed",
      output: "all 42 tests passed",
    });
    expect(historyList[1]).toMatchObject({
      turnId: "turn-2-crashed",
      completed: false,
      user: "Deploy STG lane and verify",
      reply: "STG lane updated; starting 7 acceptance cases...",
    });

    // Enforce strict maxBytes wire budget in recentTurns mode on large payloads.
    const bigAgent = kiteAcpConnector({
      machine: "fixture",
      workspaces: [f.root],
      terminalPath: "none",
      defaultProvider: "antigravity",
      stateDirectory: directory(),
      repository: { list: async () => [crashedRecord], create: async () => crashedRecord },
      inspect: async () => ({ state: "released" }),
    });
    const out: RpcMessage[] = [];
    const conn = bigAgent((m) => out.push(m));
    await conn.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await conn.receive({
      id: 2,
      method: "_kite/session/read",
      params: { sessionId: crashedRecord.id, recentTurns: 4, maxBytes: 700 },
    });
    const bounded = object(out.at(-1)?.result);
    expect(Buffer.byteLength(JSON.stringify(bounded))).toBeLessThanOrEqual(700);
    expect(bounded.cwd).toBe(homeDir);
    expect(bounded.inWorkspace).toBe(false);
    conn.close();

    // External-client-owned active working turn reads live kite_stream checkpoints from history.jsonl.
    const liveThread = "2652bd2a-7065-1761-0c46-aa894dc1c28b";
    const liveHdir = join(homeDir, ".local/state/kite/harnesses", liveThread);
    mkdirSync(liveHdir, { recursive: true });
    writeFileSync(
      join(liveHdir, "history.jsonl"),
      `${[
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "live-turn-1" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "Monitor rollout" }],
          },
        }),
        JSON.stringify({
          id: "stream-1",
          type: "kite_stream",
          payload: { prefix: [], text: "Rollout 1/2 pods ready..." },
        }),
        JSON.stringify({
          id: "stream-1",
          type: "kite_stream",
          payload: { text: " checking health." },
        }),
      ].join("\n")}\n`,
    );
    const liveRecord: SessionRecord = {
      id: "9".repeat(32),
      provider: "antigravity",
      title: "Live interactive session",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 3000,
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: liveThread },
    };
    const liveOut: RpcMessage[] = [];
    const liveConn = kiteAcpConnector({
      machine: "fixture",
      workspaces: [f.root],
      terminalPath: "none",
      defaultProvider: "antigravity",
      stateDirectory: directory(),
      repository: { list: async () => [liveRecord], create: async () => liveRecord },
      inspect: async () => ({ state: "working", activeTurnId: "live-turn-1" }),
    })((m) => liveOut.push(m));
    await liveConn.receive({ id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await liveConn.receive({
      id: 2,
      method: "_kite/session/read",
      params: { sessionId: liveRecord.id },
    });
    expect(object(liveOut.at(-1)?.result)).toMatchObject({
      sessionId: liveRecord.id,
      turnId: "live-turn-1",
      state: "working",
      completed: false,
      stopReason: "in_progress",
      user: "Monitor rollout",
      reply: "Rollout 1/2 pods ready... checking health.",
    });
    liveConn.close();

    // Empty crashed trailing turn falls back to last completed turn for single-turn read,
    // while recentTurns still surfaces the empty trailing turn's user prompt.
    const emptyCrashThread = "3652bd2a-7065-1761-0c46-aa894dc1c28b";
    const emptyHdir = join(homeDir, ".local/state/kite/harnesses", emptyCrashThread);
    mkdirSync(emptyHdir, { recursive: true });
    writeFileSync(
      join(emptyHdir, "history.jsonl"),
      `${[
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "done-1" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "Done 1" }],
          },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_complete", turn_id: "done-1" },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "empty-crash-2" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "Do step 2" }],
          },
        }),
      ].join("\n")}\n`,
    );
    const emptyCrashRecord: SessionRecord = {
      id: "a".repeat(32),
      provider: "antigravity",
      title: "Empty crash",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: 1000,
      updated_ms: 3000,
      reference: {
        source: "kite:harness",
        agent: "antigravity",
        kind: "id",
        value: emptyCrashThread,
      },
    };
    expect(
      historyTurn(emptyCrashRecord, undefined, {
        includeIncomplete: true,
        incompleteStatus: "interrupted",
      }),
    ).toMatchObject({ turnId: "done-1", reply: "Done 1", completed: true });
    const emptyCrashRecent = historyRecentTurns(emptyCrashRecord, 4, {
      includeIncomplete: true,
      incompleteStatus: "interrupted",
    });
    expect(emptyCrashRecent.map((t) => t.turnId)).toEqual(["done-1", "empty-crash-2"]);
    expect(emptyCrashRecent[1]?.user).toBe("Do step 2");

    // Codex rollout with user before task_started and custom_tool_call / custom_tool_call_output.
    const codexThreadId = "019a2773-6a91-7da3-844c-bfbd233f151b";
    const codexDir = join(homeDir, ".codex/sessions/2026/12/15");
    mkdirSync(codexDir, { recursive: true });
    writeFileSync(
      join(codexDir, `rollout-2026-12-15T09-00-00-${codexThreadId}.jsonl`),
      `${[
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "input_text", text: "Audit release status" }],
          },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_started", turn_id: "codex-turn-1" },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "custom_tool_call",
            call_id: "ct1",
            name: "shell",
            input: JSON.stringify({ cmd: "git status -sb" }),
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "custom_tool_call_output",
            call_id: "ct1",
            output: [{ type: "input_text", text: "## main" }],
          },
        }),
        JSON.stringify({
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "Working tree is clean." }],
          },
        }),
        JSON.stringify({
          type: "event_msg",
          payload: { type: "task_complete", turn_id: "codex-turn-1" },
        }),
      ].join("\n")}\n`,
    );
    const codexRecord: SessionRecord = {
      id: "8".repeat(32),
      provider: "codex",
      title: "Codex audit",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: codexThreadId },
    };
    const codexTurns = historyRecentTurns(codexRecord, 4, { includeIncomplete: true });
    expect(codexTurns).toHaveLength(1);
    expect(codexTurns[0]).toMatchObject({
      turnId: "codex-turn-1",
      user: "Audit release status",
      reply: "Working tree is clean.",
      completed: true,
    });
    expect(codexTurns[0]?.tools[0]).toMatchObject({
      command: "git status -sb",
      status: "completed",
      output: "## main",
    });

    // Large >4 MiB Codex rollout: streaming skeleton preserves early turns, cross-boundary
    // user prompts, multi-byte UTF-8 across 256 KiB chunk boundaries, per-turn ISO timestamps,
    // exact turnId lookup, injected-context stripping, and truncated=true on unclosed turns.
    const bigThreadId = "11111111-2222-7333-8444-555555555555";
    const bigLines: string[] = [
      JSON.stringify({
        timestamp: "2026-12-30T01:00:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [
            {
              type: "input_text",
              text: "Turn 1: 仅记录和提醒，不自动执行；请解释 <kite-todo-delta>必须保留这段</kite-todo-delta> 的含义",
            },
          ],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:00:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-01" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:01:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "收到，仅记录与提醒。" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:01:02.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "turn-01" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T09:10:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "Turn 20: 按功能模块汇总进度" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T09:10:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-20" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T09:11:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "好的，改为按功能汇总。" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T09:11:05.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "turn-20" },
      }),
      // Turn 21 spans the 4 MiB boundary with huge tool dumps and Chinese UTF-8 across chunk reads.
      JSON.stringify({
        timestamp: "2026-12-30T10:00:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [
            { type: "input_text", text: `Turn 21: 核对结算和报表进度 ${"中".repeat(120)}` },
          ],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T10:00:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-21" },
      }),
    ];
    for (let i = 0; i < 42; i++) {
      bigLines.push(
        JSON.stringify({
          timestamp: "2026-12-30T10:02:00.000Z",
          type: "response_item",
          payload: {
            type: "function_call_output",
            call_id: `big-call-${i}`,
            output: "X".repeat(100_000),
          },
        }),
      );
    }
    bigLines.push(
      JSON.stringify({
        timestamp: "2026-12-30T10:05:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "已按功能核对结算与报表进度。" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T10:05:05.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "turn-21" },
      }),
      // Turn 22 lives wholly inside the 4 MiB tail.
      JSON.stringify({
        timestamp: "2026-12-30T11:00:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "Turn 22: 确认最终清单" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T11:00:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "turn-22" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T11:00:30.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "最终功能清单已确认。" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T11:00:35.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "turn-22" },
      }),
    );
    writeFileSync(
      join(codexDir, `rollout-2026-12-30T01-00-00-${bigThreadId}.jsonl`),
      `${bigLines.join("\n")}\n`,
    );
    const bigRecord: SessionRecord = {
      id: "9".repeat(32),
      provider: "codex",
      title: "Big Codex rollout",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: bigThreadId },
    };
    const allBigTurns = historyRecentTurns(bigRecord, 16, { includeIncomplete: true });
    expect(allBigTurns.map((t) => t.turnId)).toEqual(["turn-01", "turn-20", "turn-21", "turn-22"]);
    expect(allBigTurns[0]?.user).toBe(
      "Turn 1: 仅记录和提醒，不自动执行；请解释 <kite-todo-delta>必须保留这段</kite-todo-delta> 的含义",
    );
    expect(allBigTurns[0]?.updatedAt).toBe("2026-12-30T01:01:02.000Z");
    expect(allBigTurns[1]?.updatedAt).toBe("2026-12-30T09:11:05.000Z");
    expect(allBigTurns[2]?.user).toContain("Turn 21: 核对结算和报表进度");
    expect(allBigTurns[2]?.user).not.toContain("\uFFFD");
    expect(allBigTurns[2]?.truncated).toBe(true);
    expect(allBigTurns[3]?.truncated).toBe(false);
    expect(allBigTurns[3]?.updatedAt).toBe("2026-12-30T11:00:35.000Z");

    const turn20 = historyTurn(bigRecord, "turn-20", { includeIncomplete: true });
    expect(turn20).toMatchObject({
      turnId: "turn-20",
      user: "Turn 20: 按功能模块汇总进度",
      reply: "好的，改为按功能汇总。",
      updatedAt: "2026-12-30T09:11:05.000Z",
    });

    // Unclosed 5 MiB turn whose tool calls occurred in the skeleton prefix MUST report truncated=true
    // both when left open at EOF and when superseded by a subsequent task_started!
    const openBigThread = "22222222-3333-4444-8555-666666666666";
    const openBigLines: string[] = [
      JSON.stringify({
        timestamp: "2026-12-30T12:00:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "Unclosed skeleton turn" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T12:00:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "unclosed-1" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T12:00:02.000Z",
        type: "response_item",
        payload: {
          type: "function_call",
          call_id: "prefix-cmd",
          name: "exec",
          arguments: '{"cmd":"ls"}',
        },
      }),
    ];
    for (let i = 0; i < 50; i++) {
      openBigLines.push(
        JSON.stringify({
          timestamp: "2026-12-30T12:01:00.000Z",
          type: "response_item",
          payload: {
            type: "function_call_output",
            call_id: `prefix-out-${i}`,
            output: "Y".repeat(100_000),
          },
        }),
      );
    }
    openBigLines.push(
      JSON.stringify({
        timestamp: "2026-12-30T12:02:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "Partial reply in tail." }],
        },
      }),
    );
    writeFileSync(
      join(codexDir, `rollout-2026-12-30T12-00-00-${openBigThread}.jsonl`),
      `${openBigLines.join("\n")}\n`,
    );
    const openBigRecord: SessionRecord = {
      id: "7".repeat(32),
      provider: "codex",
      title: "Unclosed big rollout",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: openBigThread },
    };
    const openBigTurn = historyTurn(openBigRecord, undefined, { includeIncomplete: true });
    expect(openBigTurn).toMatchObject({
      turnId: "unclosed-1",
      reply: "Partial reply in tail.",
      completed: false,
      truncated: true,
    });
    const openBigRecent = historyRecentTurns(openBigRecord, 4, { includeIncomplete: true });
    expect(openBigRecent[0]?.truncated).toBe(true);
  } finally {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
    if (previousCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = previousCodexHome;
  }
});

test("Codex ACP spawn surfaces turboActive and submit refreshes todo context via developerInstructions without polluting turn/start.input or persisted history", async () => {
  const prevTodoPath = process.env.KITE_TODO_CONTEXT_PATH;
  const prevHome = process.env.HOME;
  const prevCodexHome = process.env.CODEX_HOME;
  const root = directory();
  const repoDir = join(root, "billing-api");
  mkdirSync(repoDir, { recursive: true });
  const todoPath = join(root, "todo-context.json");
  const nowSecs = Math.floor(Date.now() / 1000);
  const makeSnap = (rev: string, status: string) =>
    JSON.stringify({
      version: 1,
      revision: rev,
      as_of: nowSecs,
      utc_offset_minutes: 480,
      execution_enabled: false,
      features: [
        {
          feature_id: "release::结算（Billing）",
          name: "结算（Billing）",
          list: "release",
          scope_class: "release_cycle",
          repos: ["billing-api"],
          delivery_status: status,
          remaining_gaps: [
            {
              id: 1,
              project: "billing-api",
              title: "结算核对",
              next: `当前状态 ${status}`,
              status,
              source: "session:peer-east:33333333",
            },
          ],
          updated: nowSecs,
        },
      ],
    });
  writeFileSync(todoPath, makeSnap("rev-codex-1", "verifying"));
  process.env.KITE_TODO_CONTEXT_PATH = todoPath;
  process.env.HOME = root;
  process.env.CODEX_HOME = join(root, ".codex");
  const codexThreadId = "33333333-4444-4555-8666-777777777777";
  const codexSessionDir = join(root, ".codex/sessions/2026/12/30");
  mkdirSync(codexSessionDir, { recursive: true });
  const rolloutPath = join(codexSessionDir, `rollout-2026-12-30T10-00-00-${codexThreadId}.jsonl`);
  writeFileSync(rolloutPath, "");
  try {
    const records: SessionRecord[] = [];
    const submittedInputs: Json[] = [];
    const developerUpdates: string[] = [];
    const outputs: RpcMessage[] = [];
    const agent = new KiteAcp(
      {
        machine: "peer-east",
        terminalPath: "/owned/herdr-core",
        workspaces: [root],
        stateDirectory: root,
        defaultProvider: "codex",
        inspect: async () => ({ state: "idle" }),
        repository: {
          list: async () => records,
          async create(provider, cwd, title, delegation) {
            const record: SessionRecord = {
              id: "d".repeat(32),
              provider: provider as SessionRecord["provider"],
              cwd,
              title,
              reference: { source: "kite:codex", agent: "codex", kind: "id", value: codexThreadId },
              ...(delegation ? { delegation } : {}),
            };
            records.push(record);
            return record;
          },
        },
        async backend(_record, event): Promise<AcpBackend> {
          let turnNo = 0;
          return {
            thread: codexThreadId,
            model: "gpt-6.2-sol",
            effort: "max",
            async call(method, params) {
              if (method === "thread/resume") {
                const dev = object(params).developerInstructions;
                if (typeof dev === "string") developerUpdates.push(dev);
                return { thread: { id: codexThreadId, status: { type: "idle" } } };
              }
              if (method === "turn/start") {
                const turnInput = array(object(params).input ?? []);
                submittedInputs.push(turnInput);
                turnNo++;
                const id = `t-${turnNo}`;
                const userText = turnInput.map((blk) => String(object(blk).text ?? "")).join("\n");
                // Persist realistic Codex rollout records as app-server does.
                const persisted = `${[
                  JSON.stringify({
                    timestamp: `2026-12-30T10:0${turnNo}:00.000Z`,
                    type: "response_item",
                    payload: {
                      type: "message",
                      role: "user",
                      content: [{ type: "input_text", text: userText }],
                    },
                  }),
                  JSON.stringify({
                    timestamp: `2026-12-30T10:0${turnNo}:01.000Z`,
                    type: "event_msg",
                    payload: { type: "task_started", turn_id: id },
                  }),
                  JSON.stringify({
                    timestamp: `2026-12-30T10:0${turnNo}:02.000Z`,
                    type: "response_item",
                    payload: {
                      type: "message",
                      role: "assistant",
                      content: [{ type: "output_text", text: `ok-${turnNo}` }],
                    },
                  }),
                  JSON.stringify({
                    timestamp: `2026-12-30T10:0${turnNo}:03.000Z`,
                    type: "event_msg",
                    payload: { type: "task_complete", turn_id: id },
                  }),
                ].join("\n")}\n`;
                writeFileSync(rolloutPath, persisted, { flag: "a" });
                queueMicrotask(() => {
                  event({
                    method: "item/completed",
                    params: {
                      threadId: codexThreadId,
                      turnId: id,
                      item: { id: `m-${turnNo}`, type: "agentMessage", text: `ok-${turnNo}` },
                    },
                  });
                  event({
                    method: "turn/completed",
                    params: { threadId: codexThreadId, turn: { id, status: "completed" } },
                  });
                });
                return { turn: { id } };
              }
              return {};
            },
            write() {},
            close() {},
          };
        },
      },
      (msg) => outputs.push(msg),
    );
    const send = async (id: number, method: string, params: ObjectValue) => {
      const prevLen = outputs.length;
      await agent.receive({ id, method, params });
      return outputs.slice(prevLen).find((m) => m.id === id);
    };
    await send(1, "initialize", { protocolVersion: 1 });
    const spawned = await send(2, "session/new", {
      cwd: repoDir,
      mcpServers: [],
      _meta: {
        kite: {
          controlPlaneVersion: 2,
          provider: "codex",
          delegation: {
            policy: "auto",
            inheritedFromParent: true,
            spawnedBy: { machine: "peer-east", sessionId: "a".repeat(32) },
          },
        },
      },
    });
    const spawnRes = object(spawned?.result);
    const sessionId = string(spawnRes.sessionId);
    expect(object(object(spawnRes._meta).kite).turboActive).toBe(true);

    // Turn 1: same rev-codex-1 as seeded on spawn -> NO developerInstructions refresh.
    await send(3, "_kite/session/submit", {
      sessionId,
      prompt: [{ type: "text", text: "检查结算进展" }],
      waitMs: 2000,
    });
    expect(developerUpdates).toHaveLength(0);
    expect(array(submittedInputs[0])).toHaveLength(1);

    // Turn 2: literal user message quoting <kite-todo-delta> alongside a revision-bump refresh
    // MUST preserve the user's literal tag text verbatim in rollout + ACP readback while still
    // delivering the refreshed todo block exclusively via thread/resume developerInstructions!
    const literalTagPrompt = "请解释 <kite-todo-delta>必须保留这段</kite-todo-delta> 的含义";
    writeFileSync(todoPath, makeSnap("rev-codex-2", "blocked"));
    await send(4, "_kite/session/submit", {
      sessionId,
      prompt: [{ type: "text", text: literalTagPrompt }],
      waitMs: 2000,
    });
    expect(developerUpdates).toHaveLength(1);
    expect(developerUpdates[0]).toContain("<kite-working-anchor");
    expect(developerUpdates[0]).toContain("<kite-todo-delta");
    expect(developerUpdates[0]).toContain("blocked");
    const secondInput = array(submittedInputs[1]).map(object);
    expect(secondInput).toHaveLength(1);
    expect(secondInput[0]?.text).toBe(literalTagPrompt);

    // Turn 3: sole-tag literal user message MUST NOT disappear on readback.
    const soleTagPrompt = "<kite-todo-delta>单标签原文</kite-todo-delta>";
    await send(5, "_kite/session/submit", {
      sessionId,
      prompt: [{ type: "text", text: soleTagPrompt }],
      waitMs: 2000,
    });

    // Persisted multi-turn ACP readback has pure user messages with literal tag quotes intact
    // and zero internal injected XML.
    const multiRead = await send(6, "_kite/session/read", { sessionId, recentTurns: 4 });
    const turns = array(object(multiRead?.result).turns).map(object);
    expect(turns.map((t) => t.user)).toEqual(["检查结算进展", literalTagPrompt, soleTagPrompt]);
    expect(turns.every((t) => t.timestampSource === "recorded")).toBe(true);
    agent.close();
  } finally {
    if (prevTodoPath === undefined) delete process.env.KITE_TODO_CONTEXT_PATH;
    else process.env.KITE_TODO_CONTEXT_PATH = prevTodoPath;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
  }
});

test("historyRecentTurns and historyTurn emit per-turn timestampSource and propagate pendingUser and tool field truncations", () => {
  const prevHome = process.env.HOME;
  const prevCodexHome = process.env.CODEX_HOME;
  const homeDir = directory();
  process.env.HOME = homeDir;
  process.env.CODEX_HOME = join(homeDir, ".codex");
  const codexDir = join(homeDir, ".codex/sessions/2026/12/30");
  mkdirSync(codexDir, { recursive: true });
  try {
    // 1. Mixed legacy untimestamped UUIDv4 + upgraded timestamped UUIDv4 + cross-midnight UUIDv7
    //    + untimestamped UUIDv7.
    const mixedThread = "44444444-5555-4666-8777-888888888888";
    const legacyV4 = "11111111-1111-4111-8111-111111111111";
    const recordedV4 = "22222222-2222-4222-8222-222222222222";
    // UUIDv7 encoding 2026-12-29T23:59:30.000Z (1798588770000 ms = 0x01a2c38f7ee0).
    const crossMidnightMsHex = Date.parse("2026-12-29T23:59:30.000Z")
      .toString(16)
      .padStart(12, "0");
    const crossMidnightV7 = `${crossMidnightMsHex.slice(0, 8)}-${crossMidnightMsHex.slice(8, 12)}-7000-8000-000000000001`;
    const untimestampedV7 = `${crossMidnightMsHex.slice(0, 8)}-${crossMidnightMsHex.slice(8, 12)}-7000-8000-000000000002`;
    const mixedLines = [
      // Legacy untimestamped UUIDv4 -> file_mtime
      JSON.stringify({
        type: "event_msg",
        payload: { type: "task_started", turn_id: legacyV4 },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "Legacy untimestamped turn" }],
        },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "Legacy reply" }],
        },
      }),
      JSON.stringify({
        type: "event_msg",
        payload: { type: "task_complete", turn_id: legacyV4 },
      }),
      // Upgraded timestamped UUIDv4 -> recorded
      JSON.stringify({
        timestamp: "2026-12-30T00:01:00.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: recordedV4 },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T00:01:01.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "Recorded reply" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T00:01:01.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: recordedV4 },
      }),
      // Cross-midnight UUIDv7 with genuine recorded completion timestamp -> recorded (NOT overwritten by UUIDv7 start!)
      JSON.stringify({
        timestamp: "2026-12-29T23:59:30.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: crossMidnightV7 },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T00:02:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "Cross-midnight done" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T00:02:00.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: crossMidnightV7 },
      }),
      // Untimestamped UUIDv7 -> turn_id
      JSON.stringify({
        type: "event_msg",
        payload: { type: "task_started", turn_id: untimestampedV7 },
      }),
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "UUIDv7 fallback reply" }],
        },
      }),
      JSON.stringify({
        type: "event_msg",
        payload: { type: "task_complete", turn_id: untimestampedV7 },
      }),
    ];
    writeFileSync(
      join(codexDir, `rollout-2026-12-30T00-02-00-${mixedThread}.jsonl`),
      `${mixedLines.join("\n")}\n`,
    );
    const mixedRecord: SessionRecord = {
      id: "8".repeat(32),
      provider: "codex",
      title: "Mixed timestamp sources",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: mixedThread },
    };
    const mixedTurns = historyRecentTurns(mixedRecord, 8);
    expect(mixedTurns).toHaveLength(4);
    expect(mixedTurns[0]?.timestampSource).toBe("file_mtime");
    expect(mixedTurns[1]).toMatchObject({
      turnId: recordedV4,
      updatedAt: "2026-12-30T00:01:01.000Z",
      timestampSource: "recorded",
    });
    expect(mixedTurns[2]).toMatchObject({
      turnId: crossMidnightV7,
      updatedAt: "2026-12-30T00:02:00.000Z",
      timestampSource: "recorded",
    });
    expect(mixedTurns[3]).toMatchObject({
      turnId: untimestampedV7,
      updatedAt: "2026-12-29T23:59:30.000Z",
      timestampSource: "turn_id",
    });

    // 2. B-5: 262,145-byte pre-task_started pendingUser MUST propagate truncated: true
    //    on BOTH completed and incomplete turns.
    const pendingThread = "55555555-6666-4777-8888-999999999999";
    const pendingLines = [
      JSON.stringify({
        timestamp: "2026-12-30T01:00:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "A".repeat(262_145) }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:00:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "pending-complete-1" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:00:02.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "short reply" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:00:03.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "pending-complete-1" },
      }),
      // Incomplete turn with oversized pendingUser
      JSON.stringify({
        timestamp: "2026-12-30T01:01:00.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "user",
          content: [{ type: "input_text", text: "B".repeat(262_145) }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:01:01.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "pending-open-2" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T01:01:02.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "partial reply" }],
        },
      }),
    ];
    writeFileSync(
      join(codexDir, `rollout-2026-12-30T01-01-00-${pendingThread}.jsonl`),
      `${pendingLines.join("\n")}\n`,
    );
    const pendingRecord: SessionRecord = {
      id: "9".repeat(32),
      provider: "codex",
      title: "Oversized pending user",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: pendingThread },
    };
    const pendingTurns = historyRecentTurns(pendingRecord, 4, { includeIncomplete: true });
    expect(pendingTurns).toHaveLength(2);
    expect(pendingTurns[0]).toMatchObject({
      turnId: "pending-complete-1",
      completed: true,
      truncated: true,
    });
    expect(pendingTurns[1]).toMatchObject({
      turnId: "pending-open-2",
      completed: false,
      truncated: true,
    });

    // 3. B-5: 32,769-byte tool output (within 64 KiB response budget) & >2048-byte tool command
    //    MUST propagate truncated: true on both completed and incomplete turns.
    const toolThread = "66666666-7777-4888-8999-aaaaaaaaaaaa";
    const toolLines = [
      JSON.stringify({
        timestamp: "2026-12-30T02:00:00.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "tool-out-complete" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:00:01.000Z",
        type: "response_item",
        payload: {
          type: "function_call",
          call_id: "call-1",
          name: "exec",
          arguments: '{"cmd":"echo hi"}',
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:00:02.000Z",
        type: "response_item",
        payload: {
          type: "function_call_output",
          call_id: "call-1",
          output: "X".repeat(32 * 1024 + 1),
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:00:03.000Z",
        type: "response_item",
        payload: {
          type: "message",
          role: "assistant",
          content: [{ type: "output_text", text: "done" }],
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:00:04.000Z",
        type: "event_msg",
        payload: { type: "task_complete", turn_id: "tool-out-complete" },
      }),
      // Incomplete turn with >2048-byte command and 32,769-byte output
      JSON.stringify({
        timestamp: "2026-12-30T02:01:00.000Z",
        type: "event_msg",
        payload: { type: "task_started", turn_id: "tool-cmd-open" },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:01:01.000Z",
        type: "response_item",
        payload: {
          type: "function_call",
          call_id: "c".repeat(129),
          name: "exec",
          arguments: JSON.stringify({ cmd: "Z".repeat(2049) }),
        },
      }),
      JSON.stringify({
        timestamp: "2026-12-30T02:01:02.000Z",
        type: "response_item",
        payload: {
          type: "function_call_output",
          call_id: "c".repeat(129),
          output: "ok",
        },
      }),
    ];
    writeFileSync(
      join(codexDir, `rollout-2026-12-30T02-01-00-${toolThread}.jsonl`),
      `${toolLines.join("\n")}\n`,
    );
    const toolRecord: SessionRecord = {
      id: "e".repeat(32),
      provider: "codex",
      title: "Oversized tool fields",
      preview: "",
      cwd: homeDir,
      archived: false,
      created_ms: 1000,
      updated_ms: 2000,
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: toolThread },
    };
    const completedToolTurn = historyTurn(toolRecord, "tool-out-complete");
    expect(completedToolTurn).toMatchObject({
      turnId: "tool-out-complete",
      completed: true,
      truncated: true,
    });
    const openToolTurn = historyTurn(toolRecord, "tool-cmd-open", { includeIncomplete: true });
    expect(openToolTurn).toMatchObject({
      turnId: "tool-cmd-open",
      completed: false,
      truncated: true,
    });
  } finally {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
  }
});

test("ACP snapshot, list, status, and read do not let stale -turns.json mask UI continuations while active, idle, or released", async () => {
  const homeDir = directory();
  const stateDir = directory();
  const prevHome = process.env.HOME;
  const prevCodexHome = process.env.CODEX_HOME;
  const prevHarnessDir = process.env.KITE_HARNESS_STATE_DIR;
  process.env.HOME = homeDir;
  process.env.CODEX_HOME = join(homeDir, ".codex");
  const harnessRoot = join(homeDir, ".local/state/kite/harnesses");
  process.env.KITE_HARNESS_STATE_DIR = harnessRoot;

  try {
    // 1. Managed Antigravity session: Turn 1 came via ACP (-turns.json), Turn 2 continued via UI.
    const sessionId = "7".repeat(32);
    const threadId = "10101010-2020-4030-8040-505050505050";
    const turn1Id = "11111111-2222-4333-8444-555555555551";
    const turn2Id = "11111111-2222-4333-8444-555555555552";
    const turn1At = "2027-01-01T08:00:00.000Z";
    const turn2StartAt = "2027-01-02T01:30:00.000Z";
    const turn2DoneAt = "2027-01-02T01:35:00.000Z";

    const hDir = join(harnessRoot, threadId);
    mkdirSync(hDir, { recursive: true });
    writeFileSync(
      join(hDir, "session.json"),
      JSON.stringify({
        id: sessionId,
        thread: threadId,
        provider: "antigravity",
        cwd: homeDir,
        model: "gemini-4-neon",
        command: ["agy", "acp"],
      }),
    );

    const record: SessionRecord = {
      id: sessionId,
      provider: "antigravity",
      title: "UI continuation timestamp check",
      preview: "turn 2 summary",
      cwd: homeDir,
      archived: false,
      created_ms: Date.parse("2027-01-01T07:55:00.000Z"),
      updated_ms: Date.parse(turn2StartAt),
      reference: {
        source: "kite:harness",
        agent: "antigravity",
        kind: "id",
        value: threadId,
      },
      pane_id: `kite-harness-${threadId}`,
      acp_selection: { model: "gemini-4-neon", effort: "xhigh" },
    };

    // Seed stale ACP -turns.json with Turn 1 only (plus a stale follow-up form).
    saveTurn(
      record,
      {
        turnId: turn1Id,
        user: "initial ACP prompt",
        reply: "initial ACP reply",
        tools: [],
        stopReason: "end_turn",
        lastTurnStatus: "completed",
        truncated: false,
        updatedAt: turn1At,
        timestampSource: "recorded",
        selection: { model: "gemini-4-neon", effort: "xhigh" },
      },
      stateDir,
    );

    const control = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "antigravity",
        stateDirectory: stateDir,
      },
      {
        list: async () => [record],
        create: async () => {
          throw new Error("unused");
        },
      },
    );

    // 1a. Active UI continuation (working): state.json is live & working on Turn 2, history has task_started.
    writeFileSync(
      join(hDir, "history.jsonl"),
      `${[
        {
          id: `${turn1Id}:task_started`,
          type: "event_msg",
          timestamp: "2027-01-01T07:59:00.000Z",
          payload: { type: "task_started", turn_id: turn1Id, failed: false },
        },
        {
          id: `${turn1Id}:reply`,
          type: "response_item",
          timestamp: "2027-01-01T07:59:58.000Z",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "initial ACP reply" }],
          },
        },
        {
          id: `${turn1Id}:task_complete`,
          type: "event_msg",
          timestamp: "2027-01-01T07:59:59.000Z",
          payload: { type: "task_complete", turn_id: turn1Id, failed: false },
        },
        {
          id: `${turn2Id}:task_started`,
          type: "event_msg",
          timestamp: turn2StartAt,
          payload: { type: "task_started", turn_id: turn2Id, failed: false },
        },
        {
          id: `${turn2Id}:user`,
          type: "response_item",
          timestamp: turn2StartAt,
          payload: {
            type: "message",
            role: "user",
            content: [{ type: "text", text: "UI follow-up" }],
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    writeFileSync(
      join(hDir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "working",
        revision: 18,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        turn_id: turn2Id,
      }),
    );

    const activeStatus = object(await control.status(sessionId));
    expect(activeStatus.state).toBe("working");
    expect(activeStatus.activeTurnId).toBe(turn2Id);
    expect(Date.parse(string(activeStatus.updatedAt))).toBeGreaterThanOrEqual(
      Date.parse(turn2StartAt),
    );
    expect(activeStatus.updatedAt).not.toBe(turn1At);

    const activeList = array(object(await control.list({ _meta: { kite: {} } })).sessions).map(
      object,
    );
    expect(activeList[0]?.updatedAt).toBe(activeStatus.updatedAt);

    // 1b. UI continuation completed (idle): history.jsonl has Turn 2 task_complete, state.json is done.
    writeFileSync(
      join(hDir, "history.jsonl"),
      `${[
        {
          id: `${turn1Id}:task_started`,
          type: "event_msg",
          timestamp: "2027-01-01T07:59:00.000Z",
          payload: { type: "task_started", turn_id: turn1Id, failed: false },
        },
        {
          id: `${turn1Id}:reply`,
          type: "response_item",
          timestamp: "2027-01-01T07:59:58.000Z",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "initial ACP reply" }],
          },
        },
        {
          id: `${turn1Id}:task_complete`,
          type: "event_msg",
          timestamp: "2027-01-01T07:59:59.000Z",
          payload: { type: "task_complete", turn_id: turn1Id, failed: false },
        },
        {
          id: `${turn2Id}:task_started`,
          type: "event_msg",
          timestamp: turn2StartAt,
          payload: { type: "task_started", turn_id: turn2Id, failed: false },
        },
        {
          id: `${turn2Id}:reply`,
          type: "response_item",
          timestamp: turn2DoneAt,
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "UI continuation final reply" }],
          },
        },
        {
          id: `${turn2Id}:task_complete`,
          type: "event_msg",
          timestamp: turn2DoneAt,
          payload: { type: "task_complete", turn_id: turn2Id, failed: false },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    writeFileSync(
      join(hDir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "done",
        revision: 19,
        pid: process.pid,
        start_ticks: startTicks(process.pid),
        turn_id: turn2Id,
        last_turn_status: "completed",
      }),
    );

    const idleStatus = object(await control.status(sessionId));
    expect(idleStatus).toMatchObject({
      state: "idle",
      lastTurnId: turn2Id,
      lastTurnStatus: "completed",
      updatedAt: turn2DoneAt,
    });
    const idleList = array(object(await control.list({ _meta: { kite: {} } })).sessions).map(
      object,
    );
    expect(idleList[0]?.updatedAt).toBe(turn2DoneAt);

    const idleRead = object(await control.read({ sessionId }));
    expect(idleRead).toMatchObject({
      turnId: turn2Id,
      reply: "UI continuation final reply",
      updatedAt: turn2DoneAt,
      timestampSource: "recorded",
    });

    // 1c. Archived & released (owner dead): must keep state="released", yet report Turn 2 identity & recorded timestamp!
    record.archived = true;
    writeFileSync(
      join(hDir, "state.json"),
      JSON.stringify({
        protocol: 2,
        status: "done",
        revision: 19,
        pid: 999_999_999,
        start_ticks: "dead-ticks",
        turn_id: turn2Id,
        last_turn_status: "completed",
      }),
    );

    const releasedOwner = await inspectOwner(record);
    expect(releasedOwner).toMatchObject({
      state: "released",
      lastTurnId: turn2Id,
      lastTurnStatus: "completed",
    });

    const releasedStatus = object(await control.status(sessionId));
    expect(releasedStatus).toMatchObject({
      state: "released",
      lastTurnId: turn2Id,
      lastTurnStatus: "completed",
      updatedAt: turn2DoneAt,
    });

    const releasedList = array(
      object(await control.list({ _meta: { kite: { includeArchived: true } } })).sessions,
    ).map(object);
    expect(releasedList[0]?.updatedAt).toBe(turn2DoneAt);
    expect(object(object(releasedList[0]?._meta).kite).state).toBe("released");

    const releasedRead = object(await control.read({ sessionId }));
    expect(releasedRead).toMatchObject({
      turnId: turn2Id,
      reply: "UI continuation final reply",
      updatedAt: turn2DoneAt,
      timestampSource: "recorded",
    });

    const releasedRecent = object(await control.read({ sessionId, recentTurns: 4 }));
    expect(releasedRecent.updatedAt).toBe(turn2DoneAt);
    expect(releasedRecent.turnId).toBe(turn2Id);

    // 2. Released Codex session with stale -turns.json recovers latest rollout turn & recorded timestamp.
    const codexThreadId = "88888888-9999-4aaa-8bbb-cccccccccccc";
    const codexDir = join(homeDir, ".codex/archived_sessions");
    mkdirSync(codexDir, { recursive: true });
    const codexTurn1 = "11111111-1111-4111-8111-111111111111";
    const codexTurn2 = "22222222-2222-4222-8222-222222222222";
    const codexTurn2At = "2027-01-02T04:10:00.000Z";
    writeFileSync(
      join(codexDir, `rollout-2027-01-02T04-10-00-${codexThreadId}.jsonl`),
      `${[
        {
          timestamp: "2027-01-01T10:00:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: codexTurn1 },
        },
        {
          timestamp: "2027-01-01T10:01:00.000Z",
          type: "event_msg",
          payload: { type: "task_complete", turn_id: codexTurn1 },
        },
        {
          timestamp: "2027-01-02T04:09:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: codexTurn2 },
        },
        {
          timestamp: codexTurn2At,
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "Codex UI continuation reply" }],
          },
        },
        {
          timestamp: codexTurn2At,
          type: "event_msg",
          payload: { type: "task_complete", turn_id: codexTurn2 },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const codexRecord: SessionRecord = {
      id: "9".repeat(32),
      provider: "codex",
      title: "Codex UI continuation",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2027-01-01T10:00:00.000Z"),
      updated_ms: Date.parse("2027-01-01T10:01:00.000Z"),
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: codexThreadId },
    };
    saveTurn(
      codexRecord,
      {
        turnId: codexTurn1,
        reply: "old codex reply",
        tools: [],
        stopReason: "end_turn",
        lastTurnStatus: "completed",
        truncated: false,
        updatedAt: "2027-01-01T10:01:00.000Z",
        timestampSource: "recorded",
      },
      stateDir,
    );
    const codexControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "codex",
        stateDirectory: stateDir,
      },
      {
        list: async () => [codexRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    const codexStatus = object(await codexControl.status(codexRecord.id));
    expect(codexStatus).toMatchObject({
      state: "released",
      lastTurnId: codexTurn2,
      lastTurnStatus: "completed",
      updatedAt: codexTurn2At,
    });

    // B-3 regression: recentTurns=1 with a stale older turn cached in -turns.json MUST NOT
    // displace the newer history turn or pair old reply A with new timestamp B.
    const codexRecentOne = object(
      await codexControl.read({ sessionId: codexRecord.id, recentTurns: 1 }),
    );
    expect(codexRecentOne).toMatchObject({
      turnId: codexTurn2,
      lastTurnStatus: "completed",
      completed: true,
      updatedAt: codexTurn2At,
    });
    const codexRecentOneTurns = array(codexRecentOne.turns).map(object);
    expect(codexRecentOneTurns).toHaveLength(1);
    expect(codexRecentOneTurns[0]).toMatchObject({
      turnId: codexTurn2,
      reply: "Codex UI continuation reply",
      updatedAt: codexTurn2At,
    });
    const codexRecentTwo = object(
      await codexControl.read({ sessionId: codexRecord.id, recentTurns: 2 }),
    );
    expect(codexRecentTwo.turnId).toBe(codexTurn2);
    expect(codexRecentTwo.updatedAt).toBe(codexTurn2At);
    expect(array(codexRecentTwo.turns).map((t) => object(t).turnId)).toEqual([
      codexTurn1,
      codexTurn2,
    ]);

    // B-3 regression (cache older than history window / not present in history):
    // an older cached turn Z not present in history must be ordered before newer history turn B,
    // so recentTurns=1 returns B and recentTurns=2 returns [Z, B].
    const staleOnlyCacheTurn = "00000000-0000-4000-8000-000000000001";
    const windowCacheRecord: SessionRecord = {
      ...codexRecord,
      id: "5".repeat(32),
      title: "Codex stale cache outside window",
    };
    saveTurn(
      windowCacheRecord,
      {
        turnId: staleOnlyCacheTurn,
        reply: "ancient cached reply",
        tools: [],
        stopReason: "end_turn",
        lastTurnStatus: "completed",
        truncated: false,
        updatedAt: "2026-12-30T00:00:00.000Z",
        timestampSource: "recorded",
      },
      stateDir,
    );
    const windowCacheControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "codex",
        stateDirectory: stateDir,
      },
      {
        list: async () => [windowCacheRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    const windowRecentOne = object(
      await windowCacheControl.read({ sessionId: windowCacheRecord.id, recentTurns: 1 }),
    );
    expect(windowRecentOne).toMatchObject({
      turnId: codexTurn2,
      updatedAt: codexTurn2At,
      completed: true,
    });
    expect(array(windowRecentOne.turns).map((t) => object(t).turnId)).toEqual([codexTurn2]);
    const windowRecentThree = object(
      await windowCacheControl.read({ sessionId: windowCacheRecord.id, recentTurns: 3 }),
    );
    expect(array(windowRecentThree.turns).map((t) => object(t).turnId)).toEqual([
      staleOnlyCacheTurn,
      codexTurn1,
      codexTurn2,
    ]);
    expect(windowRecentThree.turnId).toBe(codexTurn2);
    expect(windowRecentThree.updatedAt).toBe(codexTurn2At);

    // B-2 regression: archived/released Codex rollout where Turn A completed and Turn B
    // persisted an assistant reply before crashing (no task_complete) MUST surface Turn B
    // consistently across status(), default read(), and read(recentTurns).
    const crashedCodexThread = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
    const crashTurnA = "44444444-4444-4444-8444-444444444444";
    const crashTurnB = "55555555-5555-4555-8555-555555555555";
    const crashTurnADoneAt = "2027-01-02T05:00:02.000Z";
    const crashTurnBReplyAt = "2027-01-02T05:00:04.000Z";
    writeFileSync(
      join(codexDir, `rollout-2027-01-02T05-00-04-${crashedCodexThread}.jsonl`),
      `${[
        {
          timestamp: "2027-01-02T05:00:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:00:01.000Z",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "old completed reply" }],
          },
        },
        {
          timestamp: crashTurnADoneAt,
          type: "event_msg",
          payload: { type: "task_complete", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:00:03.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnB },
        },
        {
          timestamp: crashTurnBReplyAt,
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "new crashed reply" }],
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const crashedCodexRecord: SessionRecord = {
      id: "4".repeat(32),
      provider: "codex",
      title: "Codex crashed trailing turn",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2027-01-02T05:00:00.000Z"),
      updated_ms: Date.parse(crashTurnADoneAt),
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: crashedCodexThread },
    };
    const crashedCodexControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "codex",
        stateDirectory: stateDir,
      },
      {
        list: async () => [crashedCodexRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    const crashedStatus = object(await crashedCodexControl.status(crashedCodexRecord.id));
    expect(crashedStatus).toMatchObject({
      state: "released",
      lastTurnId: crashTurnB,
      lastTurnStatus: "interrupted",
      updatedAt: crashTurnBReplyAt,
    });
    const crashedDefaultRead = object(
      await crashedCodexControl.read({ sessionId: crashedCodexRecord.id }),
    );
    expect(crashedDefaultRead).toMatchObject({
      turnId: crashTurnB,
      reply: "new crashed reply",
      lastTurnStatus: "interrupted",
      completed: false,
      updatedAt: crashTurnBReplyAt,
    });
    const crashedRecent = object(
      await crashedCodexControl.read({ sessionId: crashedCodexRecord.id, recentTurns: 2 }),
    );
    expect(crashedRecent).toMatchObject({
      turnId: crashTurnB,
      lastTurnStatus: "interrupted",
      completed: false,
      updatedAt: crashTurnBReplyAt,
    });
    expect(array(crashedRecent.turns).map((t) => object(t).turnId)).toEqual([
      crashTurnA,
      crashTurnB,
    ]);

    // B-2 empty trailing turn fallback: when Turn B only wrote task_started (no public output),
    // status() and default read() must still fall back to completed Turn A.
    const emptyTailThread = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff";
    writeFileSync(
      join(codexDir, `rollout-2027-01-02T05-10-03-${emptyTailThread}.jsonl`),
      `${[
        {
          timestamp: "2027-01-02T05:10:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:10:01.000Z",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "completed before empty tail" }],
          },
        },
        {
          timestamp: "2027-01-02T05:10:02.000Z",
          type: "event_msg",
          payload: { type: "task_complete", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:10:03.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnB },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const emptyTailRecord: SessionRecord = {
      id: "3".repeat(32),
      provider: "codex",
      title: "Codex empty trailing turn",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2027-01-02T05:10:00.000Z"),
      updated_ms: Date.parse("2027-01-02T05:10:02.000Z"),
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: emptyTailThread },
    };
    const emptyTailControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "codex",
        stateDirectory: stateDir,
      },
      {
        list: async () => [emptyTailRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    expect(object(await emptyTailControl.status(emptyTailRecord.id))).toMatchObject({
      state: "released",
      lastTurnId: crashTurnA,
      lastTurnStatus: "completed",
      updatedAt: "2027-01-02T05:10:02.000Z",
    });
    expect(object(await emptyTailControl.read({ sessionId: emptyTailRecord.id }))).toMatchObject({
      turnId: crashTurnA,
      reply: "completed before empty tail",
      lastTurnStatus: "completed",
      updatedAt: "2027-01-02T05:10:02.000Z",
    });

    // B-2 managed released session with crashed non-terminal state.json + public output in history.jsonl.
    const crashedManagedThread = "cccccccc-dddd-4eee-8fff-111111111111";
    const crashedManagedDir = join(harnessRoot, crashedManagedThread);
    mkdirSync(crashedManagedDir, { recursive: true });
    writeFileSync(
      join(crashedManagedDir, "session.json"),
      JSON.stringify({
        id: "2".repeat(32),
        thread: crashedManagedThread,
        provider: "antigravity",
        cwd: homeDir,
        model: "gemini-4-neon",
        command: ["agy", "acp"],
      }),
    );
    writeFileSync(
      join(crashedManagedDir, "state.json"),
      JSON.stringify({
        status: "working",
        turn_id: crashTurnB,
        last_turn_status: "completed",
      }),
    );
    writeFileSync(
      join(crashedManagedDir, "history.jsonl"),
      `${[
        {
          timestamp: "2027-01-02T05:20:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:20:01.000Z",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "managed old reply" }],
          },
        },
        {
          timestamp: "2027-01-02T05:20:02.000Z",
          type: "event_msg",
          payload: { type: "task_complete", turn_id: crashTurnA },
        },
        {
          timestamp: "2027-01-02T05:20:03.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: crashTurnB },
        },
        {
          timestamp: "2027-01-02T05:20:04.000Z",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "managed crashed reply" }],
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const crashedManagedRecord: SessionRecord = {
      id: "2".repeat(32),
      provider: "antigravity",
      title: "Managed crashed trailing turn",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2027-01-02T05:20:00.000Z"),
      updated_ms: Date.parse("2027-01-02T05:20:02.000Z"),
      reference: {
        source: "kite:harness",
        agent: "antigravity",
        kind: "id",
        value: crashedManagedThread,
      },
    };
    const crashedManagedControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "antigravity",
        stateDirectory: stateDir,
      },
      {
        list: async () => [crashedManagedRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    expect(object(await crashedManagedControl.status(crashedManagedRecord.id))).toMatchObject({
      state: "released",
      lastTurnId: crashTurnB,
      lastTurnStatus: "interrupted",
      updatedAt: "2027-01-02T05:20:04.000Z",
    });
    expect(
      object(await crashedManagedControl.read({ sessionId: crashedManagedRecord.id })),
    ).toMatchObject({
      turnId: crashTurnB,
      reply: "managed crashed reply",
      lastTurnStatus: "interrupted",
      completed: false,
      updatedAt: "2027-01-02T05:20:04.000Z",
    });

    // B-2 cross-window (>4 MiB) regression: when an unclosed crashed turn B contains a 5 MiB
    // tool output pushing task_started(B) before the 4 MiB tail window while -turns.json caches
    // older completed Turn A, status(), default read(), and read(recentTurns=1) MUST all agree
    // on Turn B via bounded prefix recovery instead of falling back to stale cache A.
    const bigCrashThread = "dddddddd-eeee-4fff-8111-222222222222";
    const bigCrashTurnA = "66666666-6666-4666-8666-666666666666";
    const bigCrashTurnB = "77777777-7777-4777-8777-777777777777";
    const bigCrashTurnAAt = "2027-01-02T05:30:02.000Z";
    const bigCrashTurnBAt = "2027-01-02T05:30:05.000Z";
    writeFileSync(
      join(codexDir, `rollout-2027-01-02T05-30-05-${bigCrashThread}.jsonl`),
      `${[
        {
          timestamp: "2027-01-02T05:30:00.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: bigCrashTurnA },
        },
        {
          timestamp: "2027-01-02T05:30:01.000Z",
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "old cached reply before big turn" }],
          },
        },
        {
          timestamp: bigCrashTurnAAt,
          type: "event_msg",
          payload: { type: "task_complete", turn_id: bigCrashTurnA },
        },
        {
          timestamp: "2027-01-02T05:30:03.000Z",
          type: "event_msg",
          payload: { type: "task_started", turn_id: bigCrashTurnB },
        },
        {
          timestamp: "2027-01-02T05:30:04.000Z",
          type: "response_item",
          payload: {
            type: "function_call_output",
            call_id: "big-output-call",
            output: "x".repeat(5 * 1024 * 1024),
          },
        },
        {
          timestamp: bigCrashTurnBAt,
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "output_text", text: "new reply after 5 MiB tool output" }],
          },
        },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const bigCrashRecord: SessionRecord = {
      id: "1".repeat(32),
      provider: "codex",
      title: "Codex >4MiB crashed trailing turn",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2027-01-02T05:30:00.000Z"),
      updated_ms: Date.parse(bigCrashTurnAAt),
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: bigCrashThread },
    };
    saveTurn(
      bigCrashRecord,
      {
        turnId: bigCrashTurnA,
        reply: "old cached reply before big turn",
        tools: [],
        stopReason: "end_turn",
        lastTurnStatus: "completed",
        truncated: false,
        updatedAt: bigCrashTurnAAt,
        timestampSource: "recorded",
      },
      stateDir,
    );
    const bigCrashControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "codex",
        stateDirectory: stateDir,
      },
      {
        list: async () => [bigCrashRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    expect(object(await bigCrashControl.status(bigCrashRecord.id))).toMatchObject({
      state: "released",
      lastTurnId: bigCrashTurnB,
      lastTurnStatus: "interrupted",
      updatedAt: bigCrashTurnBAt,
    });
    expect(object(await bigCrashControl.read({ sessionId: bigCrashRecord.id }))).toMatchObject({
      turnId: bigCrashTurnB,
      reply: "new reply after 5 MiB tool output",
      lastTurnStatus: "interrupted",
      completed: false,
      updatedAt: bigCrashTurnBAt,
    });
    const bigCrashRecentOne = object(
      await bigCrashControl.read({ sessionId: bigCrashRecord.id, recentTurns: 1 }),
    );
    expect(bigCrashRecentOne).toMatchObject({
      turnId: bigCrashTurnB,
      lastTurnStatus: "interrupted",
      completed: false,
      updatedAt: bigCrashTurnBAt,
    });
    expect(array(bigCrashRecentOne.turns).map((t) => object(t).reply)).toEqual([
      "new reply after 5 MiB tool output",
    ]);

    // 3. Legacy untimestamped single-turn history keeps file_mtime semantics and preserves recorded -turns.json when turnId matches.
    const legacyThread = "99999999-aaaa-4bbb-8ccc-dddddddddddd";
    const legacyTurnId = "33333333-3333-4333-8333-333333333333";
    const legacyDir = join(harnessRoot, legacyThread);
    mkdirSync(legacyDir, { recursive: true });
    writeFileSync(
      join(legacyDir, "session.json"),
      JSON.stringify({
        id: "6".repeat(32),
        thread: legacyThread,
        provider: "antigravity",
        cwd: homeDir,
        model: "gemini-4-neon",
        command: ["agy", "acp"],
      }),
    );
    writeFileSync(
      join(legacyDir, "history.jsonl"),
      `${[
        { type: "event_msg", payload: { type: "task_started", turn_id: legacyTurnId } },
        {
          type: "response_item",
          payload: {
            type: "message",
            role: "assistant",
            content: [{ type: "text", text: "legacy reply" }],
          },
        },
        { type: "event_msg", payload: { type: "task_complete", turn_id: legacyTurnId } },
      ]
        .map((r) => JSON.stringify(r))
        .join("\n")}\n`,
    );
    const legacyRecord: SessionRecord = {
      id: "6".repeat(32),
      provider: "antigravity",
      title: "Legacy untimestamped",
      preview: "",
      cwd: homeDir,
      archived: true,
      created_ms: Date.parse("2026-12-29T00:00:00.000Z"),
      updated_ms: Date.parse("2026-12-29T00:01:00.000Z"),
      reference: { source: "kite:harness", agent: "antigravity", kind: "id", value: legacyThread },
    };
    const legacySummary = latestHistorySummary(legacyRecord);
    expect(legacySummary?.latest.timestampSource).toBe("file_mtime");
    saveTurn(
      legacyRecord,
      {
        turnId: legacyTurnId,
        reply: "legacy reply",
        tools: [],
        stopReason: "end_turn",
        lastTurnStatus: "completed",
        truncated: false,
        updatedAt: "2026-12-29T00:01:00.000Z",
        timestampSource: "recorded",
      },
      stateDir,
    );
    const legacyControl = new AcpControl(
      {
        machine: "t10",
        workspaces: [homeDir],
        terminalPath: "none",
        defaultProvider: "antigravity",
        stateDirectory: stateDir,
      },
      {
        list: async () => [legacyRecord],
        create: async () => {
          throw new Error("unused");
        },
      },
    );
    // Matching turnId with file_mtime history must preserve the precise recorded -turns.json timestamp.
    expect(object(await legacyControl.status(legacyRecord.id)).updatedAt).toBe(
      "2026-12-29T00:01:00.000Z",
    );
  } finally {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevCodexHome === undefined) delete process.env.CODEX_HOME;
    else process.env.CODEX_HOME = prevCodexHome;
    if (prevHarnessDir === undefined) delete process.env.KITE_HARNESS_STATE_DIR;
    else process.env.KITE_HARNESS_STATE_DIR = prevHarnessDir;
  }
});
