import {
  appendFileSync,
  chmodSync,
  closeSync,
  existsSync,
  fsyncSync,
  openSync,
  rmSync,
} from "node:fs";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";
import { Readable } from "node:stream";
import {
  array,
  check,
  type Json,
  json,
  type NativeAdapter,
  type NativeBlock,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RPC_LIMIT,
  string,
} from "@kite/protocol";
import { atomic, lines, locked, readJson, same, startTicks } from "@kite/runtime";
import { RpcTimeoutError, TurnCancelled } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { tailText } from "./acp-state";
import {
  connectHarness,
  type HarnessInfo,
  harnessDirectory,
  harnessInfo,
  migrationContext,
} from "./harness";
import { contentFingerprint, projectContent } from "./media";
import { approvalFields, permissionValues } from "./permissions";
import { nativeInput } from "./uploads";

type Queued = [NativeBlock[], string, string, Record<string, string>];
function askQuestionFields(
  name: Json | undefined,
  rawArgs: Json | undefined,
): ObjectValue[] | undefined {
  if (name !== "ask_question" && name !== "Run ask_question") return undefined;
  let parsed: ObjectValue;
  try {
    parsed = object(typeof rawArgs === "string" ? parse(rawArgs) : rawArgs);
  } catch {
    return undefined;
  }
  const rows = Array.isArray(parsed.questions) ? parsed.questions : undefined;
  if (!rows || rows.length === 0 || rows.length > 12) return undefined;
  const fields: ObjectValue[] = [];
  for (const entry of rows) {
    const row = optionalObject(entry);
    const title = optionalString(row.question || row.title).trim();
    if (!title || title.length > 16384) return undefined;
    let options: string[] | undefined;
    if (Array.isArray(row.options)) {
      if (row.options.length > 32) return undefined;
      options = [];
      for (const option of row.options) {
        if (typeof option !== "string" || !option.trim() || option.length > 2048) return undefined;
        options.push(option);
      }
    }
    fields.push({
      title,
      ...(options ? { options } : {}),
      ...(row.is_multi_select === true || row.isMultiSelect === true
        ? { isMultiSelect: true }
        : {}),
    });
  }
  return fields;
}
const textContent = (blocks: Json | NativeBlock[] | undefined): string =>
  typeof blocks === "string"
    ? blocks
    : Array.isArray(blocks)
      ? blocks
          .map(object)
          .filter((b) => b.type === "text")
          .map((b) => optionalString(b.text))
          .join("\n")
      : "";
export class Owner {
  readonly info: HarnessInfo;
  readonly epoch = crypto.randomUUID();
  readonly clients = new Set<Socket>();
  private native: NativeAdapter | undefined;
  private pending = new Map<string, ObjectValue>();
  private queued: Queued[] = [];
  private selection: [string, string, Record<string, string>] | undefined;
  private turn: string | undefined;
  private lastTurn: string | undefined;
  private lastStatus: "completed" | "failed" | "interrupted" | undefined;
  private revision = 0;
  private lastSettingsJson = "";
  private cancelled = false;
  private appends = 0;
  private saved: Json | undefined;
  private migration: string | undefined;
  private tail: Promise<unknown> = Promise.resolve();
  constructor(readonly path: string) {
    this.info = harnessInfo(readJson(join(path, "session.json")));
    const saved = join(path, "native.json");
    this.saved = existsSync(saved) ? readJson(saved, RPC_LIMIT) : undefined;
    this.migration = this.saved === undefined ? migrationContext(path) : undefined;
    const stateFile = join(path, "state.json");
    if (existsSync(stateFile)) {
      try {
        const previous = object(readJson(stateFile));
        const id = optionalString(previous.turn_id);
        const status = optionalString(previous.status);
        if (id && (status === "done" || status === "failed" || status === "cancelled")) {
          this.lastTurn = id;
          this.lastStatus =
            status === "done" ? "completed" : status === "cancelled" ? "interrupted" : "failed";
        }
      } catch {
        /* ignore unreadable previous state on cold start */
      }
    }
  }
  private serialize<T>(fn: () => Promise<T> | T): Promise<T> {
    const next = this.tail.then(fn);
    this.tail = next.catch(() => {});
    return next;
  }
  async initialize(): Promise<void> {
    this.state("idle");
    await this.connect();
  }
  private async connect(): Promise<void> {
    const conf = {
      command: this.info.command,
      cwd: this.info.cwd,
      model: this.info.model,
      route: this.info.route,
      event: (v: ObjectValue) => this.event(v),
      permission: (v: ObjectValue) => this.permission(v),
      persist: (v: Json) => {
        this.saved = v;
        atomic(join(this.path, "native.json"), v);
      },
      ...(this.saved === undefined ? {} : { saved: this.saved }),
    };
    this.native = await connectHarness(this.info.provider, conf);
  }
  private get adapter(): NativeAdapter {
    check(this.native, "native adapter unavailable");
    return this.native;
  }
  private send(socket: Socket, value: unknown): void {
    if (socket.destroyed) {
      this.clients.delete(socket);
      return;
    }
    const line = `${JSON.stringify(value)}\n`;
    if (
      Buffer.byteLength(line) > RPC_LIMIT ||
      socket.writableLength + Buffer.byteLength(line) > RPC_LIMIT
    ) {
      socket.destroy();
      this.clients.delete(socket);
      return;
    }
    socket.write(line);
  }
  private notify(method: string, params: ObjectValue): void {
    for (const client of this.clients)
      this.send(client, { method, params: { threadId: this.info.thread, ...params } });
  }
  private activeSettings(): Record<string, string> {
    const out: Record<string, string> = {};
    for (const entry of this.native?.settings ?? []) {
      out[entry.id] = entry.currentValue;
    }
    if (this.selection?.[2]) {
      for (const [key, value] of Object.entries(this.selection[2])) {
        out[key] = value;
      }
    }
    return out;
  }
  private state(status: string): void {
    this.revision++;
    if (this.turn) this.lastTurn = this.turn;
    const sessionSettings = this.activeSettings();
    this.lastSettingsJson = JSON.stringify(sessionSettings);
    atomic(join(this.path, "state.json"), {
      protocol: 2,
      status,
      revision: this.revision,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: this.lastTurn ?? null,
      ...(Object.keys(sessionSettings).length ? { session_settings: sessionSettings } : {}),
    });
  }
  private permission(request: ObjectValue): void {
    const id = `${this.epoch}:permission:${request.id}`;
    this.pending.set(id, request);
    this.state("blocked");
    if (this.pending.size === 1) this.offerPermission();
  }
  private offerPermission(): void {
    const first = this.pending.entries().next().value;
    if (!first) return;
    const [id, request] = first,
      tool = optionalObject(optionalObject(request.params).toolCall);
    for (const client of this.clients)
      this.send(client, {
        id,
        method: "item/commandExecution/requestApproval",
        params: {
          threadId: this.info.thread,
          turnId: this.turn,
          itemId: tool.toolCallId ?? id,
          ...approvalFields(tool, this.info.cwd),
          availableDecisions: ["accept", "decline"],
        },
      });
  }
  private record(id: string, payload: ObjectValue, type = "response_item"): void {
    const line = `${JSON.stringify({ id, type, payload })}\n`;
    check(Buffer.byteLength(line) <= RPC_LIMIT, "harness event exceeds transport limit");
    const fd = openSync(join(this.path, "history.jsonl"), "a", 0o600);
    try {
      appendFileSync(fd, line);
      fsyncSync(fd);
    } finally {
      closeSync(fd);
    }
  }
  private message(
    role: string,
    value: Json | undefined,
    id = crypto.randomUUID(),
    delta?: string,
  ): void {
    const content = projectContent(value, this.info.cwd);
    if (!content.length) return;
    const text = textContent(content);
    this.record(id, {
      type: "message",
      role,
      content,
      _kite_content_fingerprint: contentFingerprint(value),
    });
    if (role !== "assistant") return;
    if (delta !== undefined)
      this.notify("item/agentMessage/delta", { turnId: this.turn, itemId: id, delta });
    else
      this.notify("item/completed", {
        turnId: this.turn,
        item: { id, type: "agentMessage", text },
      });
  }
  private event(value: ObjectValue): void {
    const data = optionalObject(value.data);
    if (value.type === "assistant/message")
      this.message(
        "assistant",
        optionalObject(data.message).content,
        `${this.epoch}:${value.seq ?? crypto.randomUUID()}`,
        typeof data.delta === "string" ? data.delta : undefined,
      );
    else if (value.type === "tool/call") {
      const id = `${this.turn}:${data.callId}`;
      let command: string | undefined;
      if (typeof data.arguments === "string") {
        try {
          const raw = optionalObject(parse(data.arguments));
          command = optionalString(raw.command) || optionalString(raw.CommandLine) || undefined;
        } catch {
          // Other native tools may report arguments as plain text.
        }
      }
      this.record(id, {
        type: "function_call",
        call_id: id,
        name: data.name,
        arguments:
          typeof data.arguments === "string"
            ? data.arguments
            : JSON.stringify(data.arguments ?? {}),
      });
      this.notify("item/started", {
        turnId: this.turn,
        item: { id, type: "commandExecution", name: data.name ?? "Remote tool", command },
      });
      const questions = askQuestionFields(data.name, data.arguments);
      if (questions) {
        this.notify("item/completed", {
          turnId: this.turn,
          item: {
            id,
            type: "agentMessage",
            delivery: "async",
            providerTool: "ask_question",
            questions,
          },
        });
      }
    } else if (value.type === "tool/result") {
      const m = optionalObject(data.message),
        id = `${this.turn}:${m.toolCallId ?? m.callId ?? ""}`;
      const output = textContent(m.content);
      const retained = tailText(output, 128 * 1024);
      this.record(`${id}:result`, {
        type: "function_call_output",
        call_id: id,
        output: projectContent(m.content, this.info.cwd),
        failed: Boolean(m.isError),
        exitCode: typeof m.exitCode === "number" ? m.exitCode : undefined,
      });
      this.notify("item/completed", {
        turnId: this.turn,
        item: {
          id,
          type: "commandExecution",
          status: m.isError ? "failed" : "completed",
          exitCode: typeof m.exitCode === "number" ? m.exitCode : undefined,
          aggregatedOutput: retained,
          _meta: { outputTruncated: output !== retained },
        },
      });
    }
  }
  private finish(turn: string, status: string, error: Json = null): void {
    this.turnBoundary(
      turn,
      status === "interrupted" ? "task_aborted" : "task_complete",
      status === "failed",
    );
    this.lastTurn = turn;
    this.lastStatus =
      status === "failed" ? "failed" : status === "interrupted" ? "interrupted" : "completed";
    this.turn = undefined;
    for (const id of this.pending.keys()) this.notify("serverRequest/resolved", { requestId: id });
    this.pending.clear();
    this.queued = [];
    atomic(join(this.path, "queued.json"), []);
    this.state(status === "failed" ? "failed" : status === "interrupted" ? "cancelled" : "done");
    this.notify("turn/completed", { turn: { id: turn, status, error } });
  }
  private turnBoundary(turn: string, type: string, failed = false): void {
    this.record(`${turn}:${type}`, { type, turn_id: turn, failed }, "event_msg");
  }
  private async run(first: Queued, turn: string): Promise<void> {
    let current = first;
    try {
      while (true) {
        let [blocks, model, effort, settings] = current;
        await this.adapter.configure?.(settings);
        if (JSON.stringify(this.activeSettings()) !== this.lastSettingsJson) {
          this.state(this.pending.size ? "blocked" : "working");
        }
        if (this.migration) {
          blocks = [
            {
              type: "text",
              text: `Earlier public conversation (context only):\n${this.migration}`,
            },
            ...blocks,
          ];
          this.migration = undefined;
        }
        const output = await this.adapter.run(blocks, model, effort);
        if (output !== undefined) this.message("assistant", output);
        const next = await this.serialize(() => {
          const pending = !this.cancelled ? this.queued.shift() : undefined;
          if (pending) {
            atomic(join(this.path, "queued.json"), this.queued);
            this.selection = [pending[1], pending[2], pending[3]];
            this.adapter.prepare();
            return pending;
          }
          this.finish(turn, this.cancelled ? "interrupted" : "completed");
          return undefined;
        });
        if (!next) return;
        current = next;
      }
    } catch (error) {
      await this.serialize(() =>
        this.finish(
          turn,
          error instanceof TurnCancelled ? "interrupted" : "failed",
          error instanceof TurnCancelled
            ? null
            : {
                message:
                  error instanceof RpcTimeoutError
                    ? "Harness turn timed out; inspect the conversation before continuing"
                    : "Harness turn failed; inspect the conversation before retrying",
              },
        ),
      );
    }
  }
  request(method: string, p: ObjectValue): Promise<Json> {
    if (method === "account/read") {
      return this.native?.account
        ? this.native.account()
        : Promise.resolve({ account: null, requiresOpenaiAuth: false });
    }
    if (method === "account/rateLimits/read") {
      return this.native?.rateLimits
        ? this.native.rateLimits()
        : Promise.reject(new Error("unsupported harness operation"));
    }
    if (method === "skills/list") {
      if (!this.native?.skills) return Promise.reject(new Error("unsupported harness operation"));
      try {
        const cwds = array(p.cwds).map(string);
        check(
          cwds.length > 0 && cwds.length <= 16 && cwds.every((cwd) => cwd.startsWith("/")),
          "invalid skill working directories",
        );
        return this.native.skills(cwds);
      } catch (error) {
        return Promise.reject(error);
      }
    }
    return this.serialize(() =>
      ["initialize", "turn/start"].includes(method)
        ? locked(join(this.path, "owner.lock"), () => this.requestLocked(method, p))
        : this.requestLocked(method, p),
    );
  }
  private async requestLocked(method: string, p: ObjectValue): Promise<Json> {
    if (method === "initialize") {
      if (!this.adapter.alive()) {
        check(!this.turn, "native turn disconnected");
        this.adapter.close();
        await this.connect();
      }
      return { serverInfo: { name: "kite-harness", version: "2" } };
    }
    if (method === "initialized") return {};
    if (method === "model/list") return json({ data: this.adapter.models, nextCursor: null });
    if (method === "config/read")
      return json({
        config: {
          model: this.adapter.currentModel,
          model_reasoning_effort: this.adapter.currentEffort,
          session_settings: this.adapter.settings ?? [],
        },
      });
    if (method === "account/read") return { account: null, requiresOpenaiAuth: false };
    if (method === "thread/loaded/list") return { data: [this.info.thread] };
    check(p.threadId === this.info.thread, "harness thread mismatch");
    if (method === "thread/resume") {
      this.offerPermission();
      if (object(readJson(join(this.path, "state.json"))).status === "failed") {
        this.notify("error", {
          willRetry: false,
          error: { message: "The previous harness turn failed; inspect history before retrying" },
        });
        return { thread: { id: this.info.thread, status: { type: "systemError" } } };
      }
      return {
        thread: { id: this.info.thread, status: { type: this.turn ? "active" : "idle" } },
      };
    }
    if (method === "thread/turns/list") {
      return {
        data: this.turn
          ? [{ id: this.turn, status: "inProgress", items: [] }]
          : this.lastTurn && this.lastStatus
            ? [{ id: this.lastTurn, status: this.lastStatus, items: [] }]
            : [],
        nextCursor: null,
      };
    }
    if (method === "turn/interrupt") {
      check(this.turn && p.turnId === this.turn, "turn expired");
      this.cancelled = true;
      this.queued = [];
      atomic(join(this.path, "queued.json"), []);
      this.adapter.cancel();
      return {};
    }
    if (method === "turn/steer") {
      check(this.turn && p.expectedTurnId === this.turn, "turn expired");
    } else {
      check(method === "turn/start", "unsupported harness operation");
    }
    const model =
        p.model === undefined || p.model === null || p.model === ""
          ? this.selection?.[0] || this.adapter.currentModel
          : string(p.model),
      effort =
        p.effort === undefined || p.effort === null
          ? p.model === undefined || p.model === null || p.model === ""
            ? this.selection?.[1] || this.adapter.currentEffort
            : ""
          : optionalString(p.effort),
      row = this.adapter.models.find((r) => r.model === model);
    check(row, "model unavailable");
    const efforts = row.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    check(efforts.includes(effort) || (!efforts.length && !effort), "reasoning effort unavailable");
    const blocks = nativeInput(p.input, row, Boolean(this.adapter.skills)),
      prompt = textContent(blocks),
      settings =
        p.sessionSettings === undefined &&
        (p.model === undefined || p.model === null || p.model === "") &&
        this.selection
          ? this.selection[2]
          : permissionValues(p.sessionSettings, this.adapter.settings ?? []);
    if (this.turn) {
      check(p._kiteRequireIdle !== true, "remote session already has an active turn");
      check(!this.cancelled && this.appends < 16, "pending input limit reached");
      const delivered =
        same(this.selection, [model, effort, settings]) &&
        !this.queued.length &&
        (await this.adapter.steer(blocks));
      if (!delivered) {
        const pending: Queued[] = [...this.queued, [blocks, model, effort, settings]];
        check(
          Buffer.byteLength(JSON.stringify(pending)) <= 36 * 1024 * 1024,
          "pending input exceeds limit",
        );
        this.queued = pending;
        atomic(join(this.path, "queued.json"), pending);
      }
      this.appends++;
      this.message("user", prompt);
      return { turn: { id: this.turn, status: "inProgress" } };
    }
    if (!this.adapter.alive()) {
      this.adapter.close();
      await this.connect();
    }
    this.adapter.prepare();
    this.selection = [model, effort, settings];
    this.cancelled = false;
    this.appends = 0;
    const turn = crypto.randomUUID();
    this.turn = turn;
    this.turnBoundary(turn, "task_started");
    this.state("working");
    this.message("user", prompt, `${turn}:user`);
    queueMicrotask(() => {
      void this.run([blocks, model, effort, settings], turn);
    });
    return { turn: { id: turn, status: "inProgress" } };
  }
  private response(value: ObjectValue): Promise<void> {
    return this.serialize(async () => {
      const id = string(value.id);
      check(id === this.pending.keys().next().value, "approval expired");
      const decision = object(value.result).decision;
      check(decision === "accept" || decision === "decline", "invalid approval decision");
      const request = this.pending.get(id);
      check(request, "approval expired");
      await this.adapter.approve(request, decision === "accept");
      this.pending.delete(id);
      this.notify("serverRequest/resolved", { requestId: id });
      this.state(this.pending.size ? "blocked" : "working");
      this.offerPermission();
    });
  }
  attach(socket: Socket): void {
    this.clients.add(socket);
    socket.on("error", () => this.clients.delete(socket));
    socket.on("close", () => this.clients.delete(socket));
    void (async () => {
      try {
        for await (const line of lines(
          Readable.toWeb(socket) as ReadableStream<Uint8Array>,
          RPC_LIMIT,
        )) {
          let value: ObjectValue = {};
          try {
            value = object(parse(line));
            if (!value.method && value.id !== undefined) {
              await this.response(value);
              continue;
            }
            const result = await this.request(string(value.method), optionalObject(value.params));
            if (value.id !== undefined) this.send(socket, { id: value.id, result });
          } catch {
            if (value.id !== undefined)
              this.send(socket, {
                id: value.id,
                error: { code: -32602, message: "harness request rejected" },
              });
          }
        }
      } catch {
        /* only this client disconnects */
      } finally {
        this.clients.delete(socket);
        socket.destroy();
      }
    })();
  }
  close(): void {
    this.native?.close();
    for (const client of this.clients) client.destroy();
  }
}
export async function serveOwner(thread: string): Promise<void> {
  const path = harnessDirectory(thread),
    owner = new Owner(path);
  // This process and its native descendants own one Kite session.
  process.env.KITE_SESSION_ID = owner.info.id;
  await owner.initialize();
  const socket = join(path, "owner.sock");
  rmSync(socket, { force: true });
  const server = createServer((s) => owner.attach(s));
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(socket, () => {
      chmodSync(socket, 0o600);
      resolve();
    });
  });
  const stop = () => {
    owner.close();
    server.close();
    rmSync(socket, { force: true });
    process.exit(0);
  };
  process.once("SIGTERM", stop);
  process.once("SIGINT", stop);
  await new Promise<void>((resolve) => server.once("close", resolve));
}
