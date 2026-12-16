import {
  appendFileSync,
  chmodSync,
  closeSync,
  existsSync,
  fstatSync,
  fsyncSync,
  ftruncateSync,
  openSync,
  rmSync,
} from "node:fs";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";
import { Readable } from "node:stream";
import { currentScopeOomBaseline, readScopeOomKills, type ScopeOomBaseline } from "@kite/platform";
import {
  array,
  check,
  type Json,
  json,
  type Model,
  type NativeAdapter,
  type NativeBlock,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RPC_LIMIT,
  type SessionSetting,
  string,
} from "@kite/protocol";
import { atomic, lines, locked, readJson, same, startTicks } from "@kite/runtime";
import { RpcTimeoutError, TurnCancelled } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { tailText } from "./acp-state";
import {
  type AntigravityCatalogSnapshot,
  antigravitySettingsFromCache,
  clearAntigravityCatalogCache,
  isHarnessStateDirManaged,
  readAntigravityCatalogCache,
} from "./antigravity-catalog";
import {
  connectHarness,
  type HarnessInfo,
  harnessDirectory,
  harnessInfo,
  migrationContext,
} from "./harness";
import {
  formatChildOomNotice,
  formatFailedChildOomError,
  formatRecoveryContextBlock,
  INTERRUPTED_ERROR_DEFAULT,
  type RecoveryContext,
  sanitizeErrorObject,
  sanitizeRecoveryContext,
} from "./harness-recovery";
import { contentFingerprint, projectContent } from "./media";
import { readAntigravityUsage } from "./native/antigravity";
import { approvalFields, permissionValues } from "./permissions";
import { nativeInput } from "./uploads";

// Preserve live deltas immediately. Older clients also poll history, so a
// long-running message needs durable, bounded progress before its final row.
const CHECKPOINT_MS = 500;
const CHECKPOINT_BYTES = 64 * 1024;
const STREAM_RESUME_MAX_BYTES = 512 * 1024;
type Stream = {
  id: string;
  content: Json[];
  savedChars: number;
  unsavedBytes: number;
};
type Queued = [NativeBlock[], string, string, Record<string, string>];
export interface OwnerResourceDeps {
  currentScopeOomBaseline?: () => ScopeOomBaseline | null;
  readScopeOomKills?: (budgetUnit: string) => number | null;
}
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
  private warmCatalog: AntigravityCatalogSnapshot | undefined;
  private connectPromise: Promise<void> | undefined;
  private connectError: Error | undefined;
  private warmUsageRequest: Promise<ObjectValue> | undefined;
  private bootCancelResolvers = new Set<() => void>();
  private closeController = new AbortController();
  private pending = new Map<string, ObjectValue>();
  private queued: Queued[] = [];
  private selection: [string, string, Record<string, string>] | undefined;
  private turn: string | undefined;
  private lastTurn: string | undefined;
  private lastStatus: "completed" | "failed" | "interrupted" | undefined;
  private lastError: ObjectValue | undefined;
  private recoveredInterruption = false;
  private pendingRecoveryContext: RecoveryContext | undefined;
  private turnBaseline: ScopeOomBaseline | undefined;
  private readonly resourceDeps: Required<OwnerResourceDeps>;
  private preservedSettings: Record<string, string> | undefined;
  private revision = 0;
  private lastSettingsJson = "";
  private cancelled = false;
  private appends = 0;
  private saved: Json | undefined;
  private migration: string | undefined;
  private stream: Stream | undefined;
  private startedMessages = new Set<string>();
  private missingTerminal:
    | { turn: string; type: "task_complete" | "task_aborted"; failed: boolean; error?: ObjectValue }
    | undefined;
  private queuedDirty = false;
  private stateDirty: string | undefined;
  private checkpointTimer: ReturnType<typeof setTimeout> | undefined;
  private tail: Promise<unknown> = Promise.resolve();
  constructor(
    readonly path: string,
    deps?: OwnerResourceDeps,
  ) {
    this.resourceDeps = {
      currentScopeOomBaseline: deps?.currentScopeOomBaseline ?? (() => currentScopeOomBaseline()),
      readScopeOomKills: deps?.readScopeOomKills ?? ((unit) => readScopeOomKills(unit)),
    };
    this.info = harnessInfo(readJson(join(path, "session.json")));
    const saved = join(path, "native.json");
    this.saved = existsSync(saved) ? readJson(saved, RPC_LIMIT) : undefined;
    this.migration = this.saved === undefined ? migrationContext(path) : undefined;
    const stateFile = join(path, "state.json");
    if (existsSync(stateFile)) {
      try {
        const previous = object(readJson(stateFile));
        if (
          typeof previous.revision === "number" &&
          Number.isSafeInteger(previous.revision) &&
          previous.revision >= 0
        ) {
          this.revision = previous.revision;
        }
        if (
          previous.session_settings &&
          typeof previous.session_settings === "object" &&
          !Array.isArray(previous.session_settings)
        ) {
          const settings: Record<string, string> = {};
          for (const [key, value] of Object.entries(previous.session_settings)) {
            if (typeof value === "string") settings[key] = value;
          }
          if (Object.keys(settings).length) this.preservedSettings = settings;
        }
        const id = optionalString(previous.turn_id);
        const status = optionalString(previous.status);
        const savedLast = optionalString(previous.last_turn_status);
        if (id && (status === "done" || status === "failed" || status === "cancelled")) {
          this.lastTurn = id;
          this.lastStatus =
            status === "done" ? "completed" : status === "cancelled" ? "interrupted" : "failed";
        } else if (
          id &&
          status === "idle" &&
          (savedLast === "completed" || savedLast === "failed" || savedLast === "interrupted")
        ) {
          this.lastTurn = id;
          this.lastStatus = savedLast;
        }
        const savedError = sanitizeErrorObject(previous.last_error);
        if (savedError) this.lastError = savedError;
        this.recoveredInterruption = previous.interrupted_recovery === true;
        this.pendingRecoveryContext = sanitizeRecoveryContext(previous.recovery_context);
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
    const canFastStart =
      this.info.provider === "antigravity" &&
      this.saved === undefined &&
      isHarnessStateDirManaged(this.path) &&
      process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START !== "1";
    const cached = canFastStart ? readAntigravityCatalogCache(this.info.command) : null;
    if (cached) {
      this.warmCatalog = cached;
      this.state("idle");
      this.preservedSettings = undefined;
      this.startBackgroundConnect();
      return;
    }
    this.state("idle");
    await this.connect();
    this.preservedSettings = undefined;
    if (JSON.stringify(this.activeSettings()) !== this.lastSettingsJson) {
      this.state("idle");
    }
  }
  private startBackgroundConnect(): void {
    if (this.connectPromise || this.closeController.signal.aborted) return;
    const pending = this.connect()
      .then(() => {
        if (this.closeController.signal.aborted) {
          this.native?.close();
          this.native = undefined;
          return;
        }
        this.warmCatalog = undefined;
        this.connectError = undefined;
        if (!this.turn && JSON.stringify(this.activeSettings()) !== this.lastSettingsJson) {
          try {
            this.state(this.stateDirty ?? "idle");
            this.stateDirty = undefined;
          } catch {
            /* retain stateDirty until disk recovers */
          }
        }
      })
      .catch((error: unknown) => {
        if (this.closeController.signal.aborted) return;
        const err = error instanceof Error ? error : new Error(String(error));
        this.connectError = err;
        if (isHarnessStateDirManaged(this.path)) {
          clearAntigravityCatalogCache(this.info.command);
        }
        this.warmCatalog = undefined;
        if (!this.turn) {
          this.notify("error", {
            willRetry: false,
            error: {
              message: "Antigravity failed to initialize; inspect login/network and retry",
            },
          });
        }
      })
      .finally(() => {
        if (this.connectPromise === pending) this.connectPromise = undefined;
      });
    this.connectPromise = pending;
  }
  private async ensureConnected(waitForCancel = false): Promise<void> {
    while (!this.native || !this.native.alive()) {
      if (waitForCancel && this.cancelled) throw new TurnCancelled();
      if (this.connectPromise) {
        const pending = this.connectPromise;
        if (waitForCancel) {
          let cancelResolver: (() => void) | undefined;
          const cancelled = new Promise<"cancelled">((resolve) => {
            cancelResolver = () => resolve("cancelled");
            this.bootCancelResolvers.add(cancelResolver);
          });
          try {
            const outcome = await Promise.race([pending.then(() => "done" as const), cancelled]);
            if (outcome === "cancelled" || this.cancelled) throw new TurnCancelled();
          } finally {
            if (cancelResolver) this.bootCancelResolvers.delete(cancelResolver);
          }
        } else {
          await pending;
        }
        if (this.native?.alive()) return;
        if (this.connectError) throw this.connectError;
        continue;
      }
      this.native?.close();
      this.native = undefined;
      this.connectError = undefined;
      await this.connect();
      this.warmCatalog = undefined;
    }
  }
  private async connect(): Promise<void> {
    check(!this.closeController.signal.aborted, "harness owner closed");
    const conf = {
      command: this.info.command,
      cwd: this.info.cwd,
      model: this.info.model,
      route: this.info.route,
      stateDir: this.path,
      event: (v: ObjectValue) => this.event(v),
      permission: (v: ObjectValue) => this.permission(v),
      persist: (v: Json) => {
        this.saved = v;
        atomic(join(this.path, "native.json"), v);
      },
      ...(this.saved === undefined ? {} : { saved: this.saved }),
    };
    this.native = await connectHarness(this.info.provider, conf, this.closeController.signal);
  }
  private get adapter(): NativeAdapter {
    check(this.native, "native adapter unavailable");
    return this.native;
  }
  private get warmSettings(): SessionSetting[] {
    return this.warmCatalog ? antigravitySettingsFromCache(this.warmCatalog.mode, true) : [];
  }
  private get effectiveModels(): Model[] {
    return this.native
      ? this.native.models
      : this.warmCatalog
        ? this.warmCatalog.models
        : this.adapter.models;
  }
  private get effectiveCurrentModel(): string {
    return this.native
      ? this.native.currentModel
      : this.warmCatalog
        ? this.warmCatalog.currentModel
        : this.adapter.currentModel;
  }
  private get effectiveCurrentEffort(): string {
    return this.native
      ? this.native.currentEffort
      : this.warmCatalog
        ? this.warmCatalog.currentEffort
        : this.adapter.currentEffort;
  }
  private get effectiveSettings(): SessionSetting[] {
    return this.native
      ? (this.native.settings ?? [])
      : this.warmCatalog
        ? this.warmSettings
        : (this.adapter.settings ?? []);
  }
  private get effectiveHasSkills(): boolean {
    return this.native ? Boolean(this.native.skills) : Boolean(this.warmCatalog);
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
  private notifyClient(socket: Socket, method: string, params: ObjectValue): void {
    this.send(socket, { method, params: { threadId: this.info.thread, ...params } });
  }
  private notify(method: string, params: ObjectValue): void {
    for (const client of this.clients) this.notifyClient(client, method, params);
  }
  private activeSettings(): Record<string, string> {
    const out: Record<string, string> =
      !this.native && this.preservedSettings ? { ...this.preservedSettings } : {};
    for (const entry of this.native?.settings ?? this.warmSettings) {
      out[entry.id] = entry.currentValue;
    }
    if (this.selection?.[2]) {
      for (const [key, value] of Object.entries(this.selection[2])) {
        out[key] = value;
      }
    }
    return out;
  }
  private captureTurnBaseline(): ScopeOomBaseline | undefined {
    try {
      return this.resourceDeps.currentScopeOomBaseline() ?? undefined;
    } catch {
      return undefined;
    }
  }
  private state(status: string): void {
    this.revision++;
    if (this.turn) this.lastTurn = this.turn;
    const sessionSettings = this.activeSettings();
    this.lastSettingsJson = JSON.stringify(sessionSettings);
    const terminalMeta = !this.turn;
    atomic(join(this.path, "state.json"), {
      protocol: 2,
      status,
      revision: this.revision,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: this.lastTurn ?? null,
      ...(terminalMeta && this.lastStatus ? { last_turn_status: this.lastStatus } : {}),
      ...(terminalMeta && this.lastError ? { last_error: this.lastError } : {}),
      ...(terminalMeta && this.recoveredInterruption ? { interrupted_recovery: true } : {}),
      ...(this.pendingRecoveryContext ? { recovery_context: this.pendingRecoveryContext } : {}),
      ...(this.turn && this.turnBaseline ? { turn_baseline: this.turnBaseline } : {}),
      ...(Object.keys(sessionSettings).length ? { session_settings: sessionSettings } : {}),
    });
  }
  private permission(request: ObjectValue): void {
    this.flushStream();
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
      const size = fstatSync(fd).size;
      try {
        appendFileSync(fd, line);
        fsyncSync(fd);
      } catch (error) {
        // The sole writer must not leave a partial JSON line before a retry.
        try {
          ftruncateSync(fd, size);
        } catch {
          /* preserve the original write failure */
        }
        throw error;
      }
    } finally {
      closeSync(fd);
    }
  }
  private persistMessage(id: string, role: string, value: Json | undefined): ObjectValue[] {
    const content = projectContent(value, this.info.cwd);
    if (content.length)
      this.record(id, {
        type: "message",
        role,
        content,
        _kite_content_fingerprint: contentFingerprint(value),
      });
    return content;
  }

  private message(role: string, value: Json | undefined, id: string = crypto.randomUUID()): void {
    this.flushStream();
    const content = this.persistMessage(id, role, value);
    if (role === "assistant" && content.length)
      this.notify("item/completed", {
        turnId: this.turn,
        item: { id, type: "agentMessage", text: textContent(content) },
      });
  }

  private flushStream(): void {
    if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
    this.checkpointTimer = undefined;
    const pending = this.stream;
    if (!pending) return;
    const content = this.persistMessage(pending.id, "assistant", pending.content);
    this.stream = undefined;
    if (content.length) {
      const text = textContent(pending.content) || textContent(content);
      this.notify("item/completed", {
        ...(this.turn ? { turnId: this.turn } : {}),
        item: { id: pending.id, type: "agentMessage", text },
      });
    }
  }

  private checkpoint(): void {
    const pending = this.stream;
    if (!pending || !pending.unsavedBytes) return;
    const text = string(optionalObject(pending.content.at(-1)).text);
    // Progress rows are private to the history reader. A normal response_item
    // supersedes the whole contiguous run at every ordering boundary.
    this.record(
      pending.id,
      {
        text: text.slice(pending.savedChars),
        ...(pending.savedChars
          ? {}
          : { prefix: projectContent(pending.content.slice(0, -1), this.info.cwd) }),
      },
      "kite_stream",
    );
    pending.savedChars = text.length;
    pending.unsavedBytes = 0;
  }

  private streamMessage(id: string, value: Json | undefined, delta: string): void {
    if (this.stream && this.stream.id !== id) this.flushStream();
    if (!this.startedMessages.has(id)) {
      this.startedMessages.add(id);
      this.notify("item/started", {
        ...(this.turn ? { turnId: this.turn } : {}),
        item: { id, type: "agentMessage", text: "" },
      });
    }
    if (!Array.isArray(value) || optionalObject(value.at(-1)).type !== "text") {
      // Capture media while its source still exists. The adapter supplies the
      // complete ordered block list including any pending text for this ID.
      this.persistMessage(id, "assistant", value);
      this.stream = undefined;
      if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
      this.checkpointTimer = undefined;
    } else {
      this.stream ??= { id, content: value, savedChars: 0, unsavedBytes: 0 };
      this.stream.content = value;
      this.stream.unsavedBytes += Buffer.byteLength(delta);
      if (this.stream.unsavedBytes >= CHECKPOINT_BYTES) this.checkpoint();
      if (!this.checkpointTimer && this.stream.unsavedBytes)
        this.checkpointTimer = setTimeout(() => {
          this.checkpointTimer = undefined;
          try {
            this.checkpoint();
          } catch {
            // Keep the unsaved suffix for the next checkpoint or final flush.
            // Never let a timer exception take down the owner.
          }
        }, CHECKPOINT_MS);
    }
    this.notify("item/agentMessage/delta", { turnId: this.turn, itemId: id, delta });
  }

  private event(value: ObjectValue): void {
    const data = optionalObject(value.data);
    if (value.type === "assistant/message") {
      const id = `${this.epoch}:${value.seq ?? crypto.randomUUID()}`;
      const content = optionalObject(data.message).content;
      if (typeof data.delta === "string") this.streamMessage(id, content, data.delta);
      else this.message("assistant", content, id);
      return;
    }
    this.flushStream();
    if (value.type === "tool/call") {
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
  private retryTerminal(): void {
    if (this.missingTerminal) {
      // Retry only the uncommitted history, never the model request or an approval.
      this.turnBoundary(
        this.missingTerminal.turn,
        this.missingTerminal.type,
        this.missingTerminal.failed,
        this.missingTerminal.error,
      );
      this.missingTerminal = undefined;
    }
    if (this.queuedDirty) {
      atomic(join(this.path, "queued.json"), this.queued);
      this.queuedDirty = false;
    }
    if (this.stateDirty && !this.turn) {
      const pendingStatus = this.stateDirty;
      this.state(pendingStatus);
      this.stateDirty = undefined;
    }
  }

  private finish(
    turn: string,
    status: string,
    error: Json = null,
    recoveredInterruption = false,
  ): void {
    let errorObj =
      error && typeof error === "object" && !Array.isArray(error) ? object(error) : undefined;
    const baseline = this.turnBaseline;
    this.turnBaseline = undefined;
    let childOomKills = 0;
    if (baseline?.budget_unit && baseline.scope_oom_kills !== null) {
      try {
        const current = this.resourceDeps.readScopeOomKills(baseline.budget_unit);
        if (current !== null && current > baseline.scope_oom_kills) {
          childOomKills = current - baseline.scope_oom_kills;
        }
      } catch {
        /* live scope OOM read is strictly best-effort */
      }
    }
    const memoryLimitBytes = baseline?.memory_limit_bytes ?? undefined;
    if (childOomKills > 0) {
      const childOomContext: RecoveryContext = {
        cause: "child_oom",
        oom_events: childOomKills,
        ...(memoryLimitBytes ? { memory_limit_bytes: memoryLimitBytes } : {}),
      };
      if (status === "failed") {
        const isDiskError =
          typeof errorObj?.message === "string" &&
          errorObj.message.startsWith("Cannot persist harness");
        if (!isDiskError) {
          errorObj = {
            code: "oom_killed",
            message: formatFailedChildOomError(childOomKills, memoryLimitBytes),
          };
          error = errorObj;
        }
        this.pendingRecoveryContext = childOomContext;
      } else {
        const summary = formatChildOomNotice(childOomKills, memoryLimitBytes);
        const callId = `${turn}:cgroup_oom`;
        const args = JSON.stringify({
          oomKills: childOomKills,
          ...(memoryLimitBytes ? { memoryLimitBytes } : {}),
          unit: baseline?.budget_unit,
        });
        try {
          this.flushStream();
          this.record(callId, {
            type: "function_call",
            call_id: callId,
            name: "cgroup_oom",
            arguments: args,
          });
          this.record(`${callId}:result`, {
            type: "function_call_output",
            call_id: callId,
            output: [{ type: "text", text: summary }],
            failed: true,
          });
        } catch {
          /* best-effort diagnostic tool notice; never block turn completion */
        }
        this.notify("item/started", {
          turnId: turn,
          item: {
            id: callId,
            type: "commandExecution",
            name: "cgroup_oom",
            command: "cgroup_oom",
          },
        });
        this.notify("item/completed", {
          turnId: turn,
          item: {
            id: callId,
            type: "commandExecution",
            status: "failed",
            aggregatedOutput: summary,
            _meta: { outputTruncated: false },
          },
        });
        this.pendingRecoveryContext = childOomContext;
      }
    } else if (recoveredInterruption) {
      this.pendingRecoveryContext = {
        cause: "interrupted",
        ...(this.pending.size > 0 ? { was_blocked: true } : {}),
        ...(this.queued.length > 0 ? { discarded_queued: this.queued.length } : {}),
      };
    }
    const boundaryType: "task_complete" | "task_aborted" =
      status === "interrupted" ? "task_aborted" : "task_complete";
    const boundaryFailed = status === "failed" || (status === "interrupted" && Boolean(errorObj));
    try {
      this.turnBoundary(turn, boundaryType, boundaryFailed, errorObj);
    } catch {
      const diskError = {
        message: "Cannot persist harness history; check free disk space before continuing",
      };
      this.missingTerminal = {
        turn,
        type: "task_complete",
        failed: true,
        error: diskError,
      };
      status = "failed";
      error = diskError;
      errorObj = diskError;
      recoveredInterruption = false;
    }
    this.lastTurn = turn;
    this.lastStatus =
      status === "failed" ? "failed" : status === "interrupted" ? "interrupted" : "completed";
    this.lastError = errorObj;
    this.recoveredInterruption = recoveredInterruption;
    this.turn = undefined;
    this.startedMessages.clear();
    for (const id of this.pending.keys()) this.notify("serverRequest/resolved", { requestId: id });
    this.pending.clear();
    if (this.queued.length > 0) this.queuedDirty = true;
    this.queued = [];
    const diskStatus =
      status === "failed" ? "failed" : status === "interrupted" ? "cancelled" : "done";
    try {
      if (this.queuedDirty) {
        atomic(join(this.path, "queued.json"), []);
        this.queuedDirty = false;
      }
      this.state(diskStatus);
      this.stateDirty = undefined;
    } catch {
      // Disk errors may also prevent publishing state. Release the live turn
      // and tell attached clients instead of rejecting the detached run task.
      const diskError = {
        message: "Cannot persist harness state; check free disk space before continuing",
      };
      this.lastStatus = "failed";
      this.lastError = diskError;
      this.recoveredInterruption = false;
      this.stateDirty = "failed";
      status = "failed";
      error = diskError;
    }
    this.notify("turn/completed", { turn: { id: turn, status, error } });
  }
  private turnBoundary(turn: string, type: string, failed = false, error?: ObjectValue): void {
    this.flushStream();
    this.record(
      `${turn}:${type}`,
      { type, turn_id: turn, failed, ...(error ? { error } : {}) },
      "event_msg",
    );
  }
  private async run(first: Queued, turn: string): Promise<void> {
    let current = first;
    try {
      while (true) {
        let [blocks, model, effort, settings] = current;
        if (!this.native?.alive()) {
          await this.ensureConnected(true);
          if (this.turn !== turn) return;
          if (this.cancelled) throw new TurnCancelled();
          this.adapter.prepare();
        }
        const liveRow = this.adapter.models.find((r) => r.model === model);
        check(liveRow, "model unavailable");
        const liveEfforts = liveRow.supportedReasoningEfforts.map((e) => e.reasoningEffort);
        check(
          liveEfforts.includes(effort) || (!liveEfforts.length && !effort),
          "reasoning effort unavailable",
        );
        await this.adapter.configure?.(settings);
        if (this.turn !== turn) return;
        if (this.cancelled) throw new TurnCancelled();
        let stateSynced = false;
        if (this.pendingRecoveryContext) {
          const recovery = this.pendingRecoveryContext;
          this.pendingRecoveryContext = undefined;
          blocks = [...blocks, { type: "text", text: formatRecoveryContextBlock(recovery) }];
          try {
            this.state(this.pending.size ? "blocked" : "working");
            stateSynced = true;
          } catch {
            /* retain in-memory clear; finish() will sync state.json */
          }
        }
        if (!stateSynced && JSON.stringify(this.activeSettings()) !== this.lastSettingsJson) {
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
        if (this.turn !== turn) return;
        this.flushStream();
        if (output !== undefined) this.message("assistant", output);
        const next = await this.serialize(() => {
          if (this.turn !== turn) return undefined;
          const pending = !this.cancelled ? this.queued[0] : undefined;
          if (pending) {
            const remaining = this.queued.slice(1);
            atomic(join(this.path, "queued.json"), remaining);
            this.queued = remaining;
            this.queuedDirty = false;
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
      await this.serialize(() => {
        if (this.turn !== turn) return;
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
        );
      });
    }
  }
  request(method: string, p: ObjectValue, socket?: Socket): Promise<Json> {
    if (method === "account/read") {
      if (this.native?.account) return this.native.account();
      if (this.warmCatalog) {
        return Promise.resolve({
          account: {
            type: "antigravity",
            ...(this.warmCatalog.plan ? { planType: this.warmCatalog.plan } : {}),
          },
          requiresOpenaiAuth: false,
        });
      }
      return Promise.resolve({ account: null, requiresOpenaiAuth: false });
    }
    if (method === "account/rateLimits/read") {
      if (this.native?.rateLimits) return this.native.rateLimits();
      if (this.warmCatalog && this.info.provider === "antigravity") {
        if (!this.warmUsageRequest) {
          this.warmUsageRequest = readAntigravityUsage(this.info.command, this.info.cwd).finally(
            () => {
              this.warmUsageRequest = undefined;
            },
          );
        }
        return this.warmUsageRequest;
      }
      return Promise.reject(new Error("unsupported harness operation"));
    }
    if (method === "skills/list") {
      if (!this.native?.skills && !this.warmCatalog)
        return Promise.reject(new Error("unsupported harness operation"));
      try {
        const cwds = array(p.cwds).map(string);
        check(
          cwds.length > 0 && cwds.length <= 16 && cwds.every((cwd) => cwd.startsWith("/")),
          "invalid skill working directories",
        );
        if (this.native?.skills) return this.native.skills(cwds);
        const items = this.warmCatalog?.skills ?? [];
        return Promise.resolve({
          data: cwds.map((cwd) => ({
            cwd,
            skills: items.map((item) => ({ ...item })),
            errors: [],
          })),
        });
      } catch (error) {
        return Promise.reject(error);
      }
    }
    return this.serialize(() =>
      ["initialize", "turn/start"].includes(method)
        ? locked(join(this.path, "owner.lock"), () => this.requestLocked(method, p, socket))
        : this.requestLocked(method, p, socket),
    );
  }
  private async requestLocked(method: string, p: ObjectValue, socket?: Socket): Promise<Json> {
    if (method === "initialize") {
      try {
        this.retryTerminal();
      } catch {
        /* disk may still be full; turn/start will enforce persistence */
      }
      if (this.connectPromise && this.warmCatalog) {
        return { serverInfo: { name: "kite-harness", version: "2" } };
      }
      if (!this.native || !this.native.alive()) {
        check(!this.turn, "native turn disconnected");
        this.native?.close();
        this.native = undefined;
        this.connectError = undefined;
        await this.connect();
        this.warmCatalog = undefined;
        try {
          if (!this.turn && JSON.stringify(this.activeSettings()) !== this.lastSettingsJson) {
            this.state(this.stateDirty ?? "idle");
            this.stateDirty = undefined;
          }
        } catch {
          /* retain stateDirty until disk recovers */
        }
      }
      return { serverInfo: { name: "kite-harness", version: "2" } };
    }
    if (method === "initialized") return {};
    if (method === "model/list") return json({ data: this.effectiveModels, nextCursor: null });
    if (method === "config/read")
      return json({
        config: {
          model: this.effectiveCurrentModel,
          model_reasoning_effort: this.effectiveCurrentEffort,
          session_settings: this.effectiveSettings,
        },
      });
    if (method === "account/read") return { account: null, requiresOpenaiAuth: false };
    if (method === "thread/loaded/list") return { data: [this.info.thread] };
    check(p.threadId === this.info.thread, "harness thread mismatch");
    if (method === "thread/resume") {
      if (!this.turn) {
        try {
          this.retryTerminal();
        } catch {
          /* keep dirty state for later retry */
        }
      }
      this.offerPermission();
      if (!this.turn && this.lastStatus === "failed") {
        this.notify("error", {
          willRetry: false,
          ...(this.lastTurn ? { turnId: this.lastTurn } : {}),
          error: this.lastError ?? {
            message: "The previous harness turn failed; inspect history before retrying",
          },
        });
        return { thread: { id: this.info.thread, status: { type: "systemError" } } };
      }
      if (!this.turn && this.recoveredInterruption) {
        this.notify("error", {
          willRetry: false,
          ...(this.lastTurn ? { turnId: this.lastTurn } : {}),
          error: this.lastError ?? { message: INTERRUPTED_ERROR_DEFAULT },
        });
        return { thread: { id: this.info.thread, status: { type: "idle" } } };
      }
      if (this.turn && socket) {
        this.notifyClient(socket, "turn/started", { turn: { id: this.turn } });
        if (this.stream) {
          const text = textContent(this.stream.content);
          if (Buffer.byteLength(text) <= STREAM_RESUME_MAX_BYTES) {
            this.notifyClient(socket, "item/started", {
              turnId: this.turn,
              item: { id: this.stream.id, type: "agentMessage", text },
            });
          }
        }
      }
      return {
        thread: { id: this.info.thread, status: { type: this.turn ? "active" : "idle" } },
      };
    }
    if (method === "thread/turns/list") {
      if (!this.turn) {
        try {
          this.retryTerminal();
        } catch {
          /* best-effort disk heal */
        }
      }
      return {
        data: this.turn
          ? [{ id: this.turn, status: "inProgress", items: [] }]
          : this.lastTurn && this.lastStatus
            ? [
                {
                  id: this.lastTurn,
                  status: this.lastStatus,
                  items: [],
                  ...(this.lastError ? { error: this.lastError } : {}),
                },
              ]
            : [],
        nextCursor: null,
      };
    }
    if (method === "turn/interrupt") {
      check(this.turn && p.turnId === this.turn, "turn expired");
      this.cancelled = true;
      if (this.queued.length > 0) this.queuedDirty = true;
      this.queued = [];
      try {
        atomic(join(this.path, "queued.json"), []);
        this.queuedDirty = false;
      } catch {
        this.queuedDirty = true;
      }
      for (const cancel of this.bootCancelResolvers) cancel();
      this.bootCancelResolvers.clear();
      this.native?.cancel();
      return {};
    }
    if (method === "turn/steer") {
      check(this.turn && p.expectedTurnId === this.turn, "turn expired");
    } else {
      check(method === "turn/start", "unsupported harness operation");
    }
    const model =
        p.model === undefined || p.model === null || p.model === ""
          ? this.selection?.[0] || this.effectiveCurrentModel
          : string(p.model),
      effort =
        p.effort === undefined || p.effort === null
          ? p.model === undefined || p.model === null || p.model === ""
            ? this.selection?.[1] || this.effectiveCurrentEffort
            : ""
          : optionalString(p.effort),
      row = this.effectiveModels.find((r) => r.model === model);
    check(row, "model unavailable");
    const efforts = row.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    check(efforts.includes(effort) || (!efforts.length && !effort), "reasoning effort unavailable");
    const blocks = nativeInput(p.input, row, this.effectiveHasSkills),
      prompt = textContent(blocks),
      settings =
        p.sessionSettings === undefined &&
        (p.model === undefined || p.model === null || p.model === "") &&
        this.selection
          ? this.selection[2]
          : permissionValues(p.sessionSettings, this.effectiveSettings);
    if (this.turn) {
      check(p._kiteRequireIdle !== true, "remote session already has an active turn");
      check(!this.cancelled && this.appends < 16, "pending input limit reached");
      const delivered =
        Boolean(this.native?.alive()) &&
        same(this.selection, [model, effort, settings]) &&
        !this.queued.length &&
        (await this.adapter.steer(blocks));
      if (!delivered) {
        const pending: Queued[] = [...this.queued, [blocks, model, effort, settings]];
        check(
          Buffer.byteLength(JSON.stringify(pending)) <= 36 * 1024 * 1024,
          "pending input exceeds limit",
        );
        atomic(join(this.path, "queued.json"), pending);
        this.queued = pending;
        this.queuedDirty = false;
      }
      this.appends++;
      this.message("user", prompt);
      return { turn: { id: this.turn, status: "inProgress" } };
    }
    if (this.native) {
      if (!this.native.alive()) {
        this.native.close();
        this.native = undefined;
        await this.connect();
        this.warmCatalog = undefined;
      }
      this.retryTerminal();
      this.adapter.prepare();
    } else if (!this.connectPromise) {
      this.connectError = undefined;
      await this.connect();
      this.warmCatalog = undefined;
      this.retryTerminal();
      this.adapter.prepare();
    } else {
      this.retryTerminal();
    }
    this.selection = [model, effort, settings];
    this.cancelled = false;
    this.appends = 0;
    this.lastError = undefined;
    this.recoveredInterruption = false;
    const turn = crypto.randomUUID();
    this.turnBoundary(turn, "task_started");
    this.turn = turn;
    this.turnBaseline = this.captureTurnBaseline();
    try {
      this.state("working");
      this.stateDirty = undefined;
      this.message("user", prompt, `${turn}:user`);
    } catch (error) {
      this.finish(turn, "failed", { message: "Cannot persist harness input" });
      throw error;
    }
    this.notify("turn/started", { turn: { id: turn } });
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
            const result = await this.request(
              string(value.method),
              optionalObject(value.params),
              socket,
            );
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
    this.closeController.abort();
    for (const cancel of this.bootCancelResolvers) cancel();
    this.bootCancelResolvers.clear();
    try {
      if (this.turn) {
        this.finish(
          this.turn,
          "interrupted",
          {
            message:
              "The previous harness turn was interrupted when the owner process stopped; inspect history before continuing",
          },
          true,
        );
      } else {
        this.retryTerminal();
        this.flushStream();
      }
    } catch {
      /* best-effort persistence on shutdown; always release native runtime and clients */
    } finally {
      this.native?.close();
      for (const client of this.clients) client.destroy();
    }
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
