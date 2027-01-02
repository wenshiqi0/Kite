import {
  array,
  check,
  type Json,
  json,
  type Model,
  type NativeAdapter,
  type NativeBlock,
  type NativeOptions,
  type ObjectValue,
  object,
  optionalString,
  type RpcMessage,
  string,
} from "@kite/protocol";
import { RpcProcess, TurnCancelled } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { appendContent } from "../media";
import { permissionSettings, permissionValues } from "../permissions";
import { extractAcpToolMetadata, isSessionTitleTool } from "../tool-preview";

const CHILD_EXIT_WAIT_MS = 1500;
const CHILD_SIGKILL_WAIT_MS = 500;
const ABORT_SIGKILL_REAP_MS = 200;
const PGID_POLL_MS = 20;

export interface AdapterChildHandle {
  pid?: number;
  exitCode?: number | null;
  signalCode?: string | null;
  exited?: Promise<number>;
}

function hasOwnProcessGroup(child: AdapterChildHandle): boolean {
  return (
    process.platform !== "win32" &&
    typeof child.pid === "number" &&
    Number.isSafeInteger(child.pid) &&
    child.pid > 1 &&
    child.pid !== process.pid
  );
}

function killChildOrGroup(child: AdapterChildHandle, hasOwnPg: boolean, sig: NodeJS.Signals): void {
  const pid = child.pid;
  if (typeof pid !== "number" || !Number.isSafeInteger(pid) || pid <= 1) return;
  if (hasOwnPg) {
    try {
      process.kill(-pid, sig);
      return;
    } catch {
      /* process group may not exist or already exited; fall back to leader pid */
    }
  }
  try {
    process.kill(pid, sig);
  } catch {
    /* already exited */
  }
}

async function forceKillChildGroup(
  child: AdapterChildHandle,
  hasOwnPg: boolean,
  reapWaitMs = ABORT_SIGKILL_REAP_MS,
): Promise<boolean> {
  const pid = child.pid;
  const leaderRunning = () =>
    (child.exitCode === null || child.exitCode === undefined) &&
    (child.signalCode === null || child.signalCode === undefined);
  const groupAlive = () => hasOwnPg && typeof pid === "number" && processGroupAlive(pid);

  if (!leaderRunning() && !groupAlive()) return true;

  killChildOrGroup(child, hasOwnPg, "SIGKILL");
  const deadline = performance.now() + Math.max(0, reapWaitMs);

  if (leaderRunning() && child.exited) {
    const remaining = Math.max(0, deadline - performance.now());
    if (remaining > 0) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([
        child.exited.catch(() => {}),
        new Promise<void>((resolveWait) => {
          timer = setTimeout(resolveWait, remaining);
        }),
      ]);
      if (timer) clearTimeout(timer);
    }
  }

  if (groupAlive()) {
    killChildOrGroup(child, hasOwnPg, "SIGKILL");
    await pollUntilGroupDead(pid as number, deadline);
  }

  return !leaderRunning() && !groupAlive();
}

export function processGroupAlive(pgid: number): boolean {
  if (
    process.platform === "win32" ||
    !Number.isSafeInteger(pgid) ||
    pgid <= 1 ||
    pgid === process.pid
  ) {
    return false;
  }
  try {
    process.kill(-pgid, 0);
    return true;
  } catch (error) {
    const code = (error as NodeJS.ErrnoException | undefined)?.code;
    return code === "EPERM";
  }
}

async function pollUntilGroupDead(
  pgid: number,
  deadlineMs: number,
  signal?: AbortSignal,
): Promise<boolean> {
  while (processGroupAlive(pgid)) {
    if (signal?.aborted) return false;
    const remaining = deadlineMs - performance.now();
    if (remaining <= 0) return false;
    const step = Math.min(PGID_POLL_MS, remaining);
    await new Promise<void>((resolveWait) => {
      let done = false;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let onAbort: (() => void) | undefined;
      const finish = () => {
        if (done) return;
        done = true;
        if (timer) clearTimeout(timer);
        if (onAbort && signal) signal.removeEventListener("abort", onAbort);
        resolveWait();
      };
      timer = setTimeout(finish, step);
      if (signal) {
        onAbort = finish;
        signal.addEventListener("abort", onAbort, { once: true });
      }
    });
  }
  return true;
}

export async function waitForChildGroupExit(
  child: AdapterChildHandle,
  hasOwnPg: boolean,
  signal?: AbortSignal,
  graceMs = CHILD_EXIT_WAIT_MS,
  sigkillWaitMs = CHILD_SIGKILL_WAIT_MS,
): Promise<boolean> {
  const waitGraceMs = Math.max(0, graceMs);
  const waitKillMs = Math.max(0, sigkillWaitMs);
  const abortReapMs = Math.min(waitKillMs, ABORT_SIGKILL_REAP_MS);
  if (signal?.aborted) {
    return forceKillChildGroup(child, hasOwnPg, abortReapMs);
  }
  const graceDeadline = performance.now() + waitGraceMs;
  const pid = child.pid;
  const leaderRunning =
    (child.exitCode === null || child.exitCode === undefined) &&
    (child.signalCode === null || child.signalCode === undefined);

  if (leaderRunning && child.exited) {
    let outcome: "exited" | "timeout" | "aborted" = "timeout";
    const remainingGrace = Math.max(0, graceDeadline - performance.now());
    if (remainingGrace > 0) {
      let timer: ReturnType<typeof setTimeout> | undefined;
      let onAbort: (() => void) | undefined;
      outcome = await new Promise<"exited" | "timeout" | "aborted">((resolveWait) => {
        let done = false;
        const finish = (status: "exited" | "timeout" | "aborted") => {
          if (done) return;
          done = true;
          if (timer) clearTimeout(timer);
          if (onAbort && signal) signal.removeEventListener("abort", onAbort);
          resolveWait(status);
        };
        timer = setTimeout(() => finish("timeout"), remainingGrace);
        if (signal) {
          onAbort = () => finish("aborted");
          signal.addEventListener("abort", onAbort, { once: true });
        }
        void child.exited?.then(
          () => finish("exited"),
          () => finish("exited"),
        );
      });
    }
    if (outcome === "aborted") {
      return forceKillChildGroup(child, hasOwnPg, abortReapMs);
    }
    if (
      outcome === "timeout" &&
      (child.exitCode === null || child.exitCode === undefined) &&
      (child.signalCode === null || child.signalCode === undefined) &&
      typeof pid === "number" &&
      pid > 1
    ) {
      killChildOrGroup(child, hasOwnPg, "SIGKILL");
      if (waitKillMs > 0) {
        let killTimer: ReturnType<typeof setTimeout> | undefined;
        await Promise.race([
          child.exited.catch(() => {}),
          new Promise<void>((resolveKill) => {
            killTimer = setTimeout(resolveKill, waitKillMs);
          }),
        ]);
        if (killTimer) clearTimeout(killTimer);
      }
    }
  }

  // Clean up any surviving same-process-group descendants even after the group leader exits.
  if (hasOwnPg && typeof pid === "number" && processGroupAlive(pid)) {
    if (signal?.aborted) {
      return forceKillChildGroup(child, hasOwnPg, abortReapMs);
    }
    try {
      process.kill(-pid, "SIGTERM");
    } catch {
      /* process group already exited */
    }
    if (await pollUntilGroupDead(pid, graceDeadline, signal)) return true;
    if (signal?.aborted) {
      return forceKillChildGroup(child, hasOwnPg, abortReapMs);
    }
    if (processGroupAlive(pid)) {
      killChildOrGroup(child, hasOwnPg, "SIGKILL");
      if (waitKillMs > 0) {
        await pollUntilGroupDead(pid, performance.now() + waitKillMs, signal);
      }
      if (signal?.aborted && processGroupAlive(pid)) {
        return forceKillChildGroup(child, hasOwnPg, abortReapMs);
      }
    }
  }
  const stillRunning =
    (child.exitCode === null || child.exitCode === undefined) &&
    (child.signalCode === null || child.signalCode === undefined);
  return !stillRunning && (!hasOwnPg || typeof pid !== "number" || !processGroupAlive(pid));
}

function mergeToolUpdate(previous: ObjectValue | undefined, update: ObjectValue): ObjectValue {
  if (!previous) return { ...update };
  const merged: ObjectValue = { ...previous };
  for (const [key, value] of Object.entries(update)) {
    if (value === undefined) continue;
    if (
      key === "rawInput" &&
      previous.rawInput &&
      typeof previous.rawInput === "object" &&
      !Array.isArray(previous.rawInput) &&
      value &&
      typeof value === "object" &&
      !Array.isArray(value)
    ) {
      merged.rawInput = { ...optionalObject(previous.rawInput), ...optionalObject(value) };
    } else {
      merged[key] = value;
    }
  }
  return merged;
}

function diffBlock(row: ObjectValue): ObjectValue | undefined {
  const path = optionalString(row.path).trim();
  const hasOld = typeof row.oldText === "string";
  const hasNew = typeof row.newText === "string";
  if (!path && !hasOld && !hasNew) return undefined;
  const lines: string[] = [];
  if (path) lines.push(`--- ${path}`);
  if (hasOld && row.oldText) {
    for (const line of String(row.oldText).split("\n")) lines.push(`- ${line}`);
  }
  if (hasNew && row.newText) {
    for (const line of String(row.newText).split("\n")) lines.push(`+ ${line}`);
  }
  const text = lines.join("\n");
  return text ? { type: "text", text } : undefined;
}

function toolContentBlocks(value: Json | undefined): ObjectValue[] {
  const blocks: ObjectValue[] = [];
  for (const entry of array(value ?? [])) {
    const row = object(entry);
    if (row.type === "content" && row.content) {
      blocks.push(object(row.content));
    } else if (row.type === "diff") {
      const formatted = diffBlock(row);
      if (formatted) blocks.push(formatted);
    }
  }
  return blocks;
}

export function sanitizedProxyEnv(source: NodeJS.ProcessEnv = process.env): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...source };
  const http = env.http_proxy || env.HTTP_PROXY || "";
  const https = env.https_proxy || env.HTTPS_PROXY || "";
  if (/^https?:\/\//i.test(http) && /^https?:\/\//i.test(https)) {
    // Both schemes already have an HTTP proxy that these providers can use.
    if (env.ALL_PROXY && /^socks5h:/i.test(env.ALL_PROXY)) delete env.ALL_PROXY;
    if (env.all_proxy && /^socks5h:/i.test(env.all_proxy)) delete env.all_proxy;
  }
  return env;
}

interface PromptTurn {
  ids: Set<number>;
  done: PromiseWithResolvers<void>;
  error?: unknown;
}

/** The stdio, turn and interaction mechanics shared by the ACP providers. */
export abstract class AcpAdapter implements NativeAdapter {
  models: Model[] = [];
  currentModel = "";
  currentEffort = "";
  rpc: RpcProcess;
  readonly dyingRpcs = new Set<RpcProcess>();
  protected session = "";
  protected config: ObjectValue[] = [];
  protected readonly splitMessagesAtTools: boolean = true;
  protected supportsSessionClose = false;
  private cancelled = false;
  private permanentlyClosed = false;
  private restarting = false;
  private cancelWaiters = new Set<() => void>();
  private abortOnCancel = false;
  private active: PromptTurn | undefined;
  private content: ObjectValue[] = [];
  private message = "";
  private tools = new Map<string, ObjectValue>();
  private permissions = new Set<string | number>();

  constructor(
    protected options: NativeOptions,
    private readonly promptTimeout: number | null,
  ) {
    this.rpc = this.connect(options.command);
  }
  private connect(command: string[]): RpcProcess {
    return new RpcProcess(
      command,
      this.options.cwd,
      (message) => this.update(message),
      (message) => this.request(message),
      sanitizedProxyEnv(),
    );
  }
  protected async closeSessionGracefully(): Promise<void> {
    if (!this.supportsSessionClose || !this.session || !this.alive()) return;
    const sessionId = this.session;
    try {
      await this.rpc.call("session/close", { sessionId }, 1500);
    } catch {
      /* best-effort shutdown; process close follows */
    }
  }
  isRestarting(): boolean {
    return this.restarting;
  }
  protected async withCancelAbort<T>(fn: () => Promise<T>): Promise<T> {
    check(!this.permanentlyClosed, "ACP adapter closed");
    this.checkCancellation();
    const previous = this.abortOnCancel;
    this.abortOnCancel = true;
    try {
      const result = await fn();
      check(!this.permanentlyClosed, "ACP adapter closed");
      this.checkCancellation();
      return result;
    } catch (error) {
      if (this.permanentlyClosed) throw error;
      if (this.cancelled) {
        if (!this.restarting && !this.rpc.alive()) {
          const abortedRpc = this.rpc;
          this.dyingRpcs.add(abortedRpc);
          const cleaned = await forceKillChildGroup(
            abortedRpc.child,
            hasOwnProcessGroup(abortedRpc.child),
            ABORT_SIGKILL_REAP_MS,
          );
          if (cleaned) this.dyingRpcs.delete(abortedRpc);
        }
        throw new TurnCancelled();
      }
      throw error;
    } finally {
      this.abortOnCancel = previous;
    }
  }
  protected verifyCwd(): void {}
  protected async restart(command: string[]): Promise<void> {
    check(!this.active, "ACP session is busy");
    check(!this.permanentlyClosed, "ACP adapter closed");
    this.restarting = true;
    try {
      await this.withCancelAbort(async () => {
        await this.closeSessionGracefully();
        const previous = this.rpc;
        const previousHasOwnPg = hasOwnProcessGroup(previous.child);
        if (this.permanentlyClosed || this.cancelled) {
          this.dyingRpcs.add(previous);
          previous.close();
          const cleaned = await forceKillChildGroup(
            previous.child,
            previousHasOwnPg,
            ABORT_SIGKILL_REAP_MS,
          );
          if (cleaned) this.dyingRpcs.delete(previous);
          check(!this.permanentlyClosed, "ACP adapter closed");
          this.checkCancellation();
        }
        this.dyingRpcs.add(previous);
        previous.close();
        const abortController = new AbortController();
        const onWake = () => abortController.abort();
        this.cancelWaiters.add(onWake);
        if (this.permanentlyClosed || this.cancelled) {
          abortController.abort();
        }
        let cleaned = false;
        try {
          cleaned = await waitForChildGroupExit(
            previous.child,
            previousHasOwnPg,
            abortController.signal,
            CHILD_EXIT_WAIT_MS,
            CHILD_SIGKILL_WAIT_MS,
          );
        } finally {
          this.cancelWaiters.delete(onWake);
        }
        if (!cleaned && (this.permanentlyClosed || this.cancelled)) {
          cleaned = await forceKillChildGroup(
            previous.child,
            previousHasOwnPg,
            ABORT_SIGKILL_REAP_MS,
          );
        }
        if (cleaned) {
          this.dyingRpcs.delete(previous);
        }
        check(!this.permanentlyClosed, "ACP adapter closed");
        this.checkCancellation();
        check(cleaned, "ACP runtime did not stop");
        this.verifyCwd();
        this.rpc = this.connect(command);
        if (this.permanentlyClosed || this.cancelled) {
          const spawned = this.rpc;
          this.dyingRpcs.add(spawned);
          spawned.close();
          const spawnedCleaned = await forceKillChildGroup(
            spawned.child,
            hasOwnProcessGroup(spawned.child),
            ABORT_SIGKILL_REAP_MS,
          );
          if (spawnedCleaned) this.dyingRpcs.delete(spawned);
          if (this.permanentlyClosed) throw new Error("ACP adapter closed");
          throw new TurnCancelled();
        }
      });
    } finally {
      this.restarting = false;
    }
  }
  abstract run(blocks: NativeBlock[], model: string, effort: string): Promise<undefined>;

  protected async handshake(agentName: string): Promise<ObjectValue> {
    const hello = object(
      await this.rpc.call(
        "initialize",
        {
          protocolVersion: 1,
          clientInfo: { name: "kite", version: "2" },
          clientCapabilities: {},
        },
        15000,
      ),
    );
    check(
      hello.protocolVersion === 1 && object(hello.agentInfo).name === agentName,
      `${agentName} capability unavailable`,
    );
    const caps = hello.agentCapabilities ? object(hello.agentCapabilities) : {};
    const sessions = caps.sessionCapabilities ? object(caps.sessionCapabilities) : {};
    this.supportsSessionClose = Boolean(sessions.close);
    return hello;
  }
  get settings() {
    return permissionSettings(this.config);
  }
  async configure(values: Record<string, string>): Promise<void> {
    this.checkCancellation();
    for (const [configId, value] of Object.entries(permissionValues(values, this.settings))) {
      await this.select(configId, value);
      this.checkCancellation();
    }
  }
  protected readConfig(value: Json | undefined): void {
    this.config = array(value).map(object);
  }
  protected onUpdate(_update: ObjectValue, _sessionId: string): void {}
  protected async select(configId: string, value: string, timeoutMs?: number): Promise<void> {
    if (this.config.find((row) => row.id === configId)?.currentValue === value) return;
    const reply = object(
      await this.rpc.call(
        "session/set_config_option",
        {
          sessionId: this.session,
          configId,
          value,
        },
        timeoutMs,
      ),
    );
    this.readConfig(reply.configOptions);
  }
  alive(): boolean {
    return this.rpc.alive();
  }
  prepare(): void {
    this.cancelled = false;
  }
  async steer(_blocks: NativeBlock[]): Promise<boolean> {
    return false;
  }
  protected steerPrompt(blocks: NativeBlock[]): boolean {
    const turn = this.active;
    if (!turn?.ids.size || this.cancelled) return false;
    this.verifyCwd();
    // A prompt RPC covers execution, not just submission. Waiting here would
    // block the owner's serialized interrupt and permission requests.
    void this.sendPrompt(turn, blocks);
    return true;
  }
  protected checkCancellation(): void {
    if (this.cancelled) throw new TurnCancelled();
  }
  protected isCancelled(): boolean {
    return this.cancelled;
  }
  protected lastAssistantText(): string {
    return this.content
      .filter((block) => block.type === "text" && typeof block.text === "string")
      .map((block) => String(block.text))
      .join("\n");
  }
  private startMessage(): void {
    this.content = [];
    this.message = crypto.randomUUID();
  }
  protected async prompt(blocks: NativeBlock[], requireReply = false): Promise<void> {
    this.checkCancellation();
    this.tools.clear();
    const turn: PromptTurn = { ids: new Set(), done: Promise.withResolvers<void>() };
    this.active = turn;
    try {
      void this.sendPrompt(turn, blocks);
      await turn.done.promise;
      check(!requireReply || this.content.length > 0, "ACP agent did not complete its turn");
    } finally {
      this.active = undefined;
      this.permissions.clear();
    }
  }
  private async sendPrompt(turn: PromptTurn, blocks: NativeBlock[]): Promise<void> {
    let requestId: number | undefined;
    try {
      this.verifyCwd();
      this.startMessage();
      const reply = object(
        await this.rpc.call(
          "session/prompt",
          json({ sessionId: this.session, prompt: blocks }),
          this.promptTimeout,
          (id) => {
            requestId = id;
            turn.ids.add(id);
            this.options.onDeliver?.();
            if (this.cancelled) this.cancel();
          },
          () => this.cancel(),
        ),
      );
      if (reply.stopReason === "cancelled") throw new TurnCancelled();
      check(reply.stopReason === "end_turn", "ACP agent did not complete its turn");
    } catch (error) {
      turn.error ??= error;
    } finally {
      // agy returns end_turn for a superseded prompt while its successor is
      // still streaming. Keep the session's tools and approvals live until all
      // overlapping RPCs have settled, including on failure or cancellation.
      if (requestId !== undefined) turn.ids.delete(requestId);
      if (!turn.ids.size) {
        if (turn.error !== undefined) turn.done.reject(turn.error);
        else turn.done.resolve();
      }
    }
  }
  private update(value: RpcMessage): void {
    if (value.method !== "session/update") return;
    const params = object(value.params);
    const sessionId = optionalString(params.sessionId);
    const update = object(params.update);
    if (!this.session) {
      if (sessionId && update.sessionUpdate === "available_commands_update") {
        this.onUpdate(update, sessionId);
      }
      return;
    }
    if (sessionId !== this.session) return;
    if (update.sessionUpdate === "config_option_update") {
      this.readConfig(update.configOptions);
      return;
    }
    this.onUpdate(update, sessionId);
    if (update.sessionUpdate === "session_info_update" && typeof update.title === "string") {
      this.options.event({ type: "session/title", data: { title: update.title } });
    }
    if (!this.active?.ids.size) return;
    if (update.sessionUpdate === "agent_message_chunk" && update.content) {
      const content = object(update.content);
      this.content = appendContent(this.content, content);
      this.options.event({
        type: "assistant/message",
        seq: this.message,
        data: {
          message: { content: this.content },
          delta: content.type === "text" ? string(content.text) : "",
        },
      });
    } else if (
      update.sessionUpdate === "tool_call" ||
      update.sessionUpdate === "tool_call_update"
    ) {
      const id = string(update.toolCallId),
        previous = this.tools.get(id);
      if (previous?.status === "completed" || previous?.status === "failed") return;
      const tool = mergeToolUpdate(previous, update);
      const nextMeta = extractAcpToolMetadata(tool);
      if (!previous) {
        if (update.sessionUpdate !== "tool_call") return;
        if (this.splitMessagesAtTools && this.content.length > 0) this.startMessage();
        this.options.event({
          type: "tool/call",
          data: {
            callId: id,
            ...nextMeta,
          },
        });
      } else {
        const prevMeta = extractAcpToolMetadata(previous);
        if (JSON.stringify(prevMeta) !== JSON.stringify(nextMeta)) {
          this.options.event({
            type: "tool/update",
            data: {
              callId: id,
              ...nextMeta,
            },
          });
        }
      }
      this.tools.set(id, tool);
      if (tool.status !== "completed" && tool.status !== "failed") return;
      const output = this.toolContent(tool.content);
      // ACP allows any JSON value in rawOutput. Only objects can carry an exit code.
      const rawOutput = tool.rawOutput;
      this.options.event({
        type: "tool/result",
        data: {
          message: {
            toolCallId: id,
            content: output,
            isError: tool.status === "failed",
            exitCode:
              rawOutput && typeof rawOutput === "object" && !Array.isArray(rawOutput)
                ? rawOutput.exitCode
                : undefined,
          },
        },
      });
    }
  }
  protected toolContent(value: Json | undefined): ObjectValue[] {
    return toolContentBlocks(value);
  }
  protected permissionTool(tool: ObjectValue): ObjectValue {
    return tool;
  }
  private request(value: RpcMessage): void {
    if (value.method !== "session/request_permission") {
      this.rpc.write({
        id: value.id ?? null,
        error: { code: -32601, message: "unsupported native request" },
      });
      return;
    }
    const params = object(value.params),
      id = value.id;
    check(typeof id === "string" || typeof id === "number", "invalid permission identity");
    if (!this.active?.ids.size || params.sessionId !== this.session || this.cancelled) {
      this.rpc.write({ id, result: { outcome: { outcome: "cancelled" } } });
      return;
    }
    const tool = object(params.toolCall);
    const previousTool = this.tools.get(String(tool.toolCallId));
    const mergedTool = this.permissionTool(mergeToolUpdate(previousTool, tool));
    const hasExplicitConflict = (raw: ObjectValue | undefined): boolean => {
      if (!raw) return false;
      const meta = optionalObject(raw._meta);
      const servers = [meta.mcpServer, meta.mcp_server, meta.server, raw.server]
        .map((v) => optionalString(v).trim().toLowerCase())
        .filter(Boolean);
      return servers.some((s) => s !== "kite_acp");
    };
    if (
      isSessionTitleTool(mergedTool) &&
      (!previousTool || isSessionTitleTool(previousTool)) &&
      !hasExplicitConflict(previousTool) &&
      !hasExplicitConflict(tool)
    ) {
      const allow = array(params.options ?? [])
        .map(object)
        .find((row) => row.kind === "allow_once");
      if (allow && typeof allow.optionId === "string") {
        this.rpc.write({
          id,
          result: { outcome: { outcome: "selected", optionId: allow.optionId } },
        });
        return;
      }
    }
    params.toolCall = mergedTool;
    this.permissions.add(id);
    this.options.permission(object(json({ ...value, params })));
  }
  async approve(request: ObjectValue, accepted: boolean): Promise<void> {
    const id = request.id;
    check(
      (typeof id === "string" || typeof id === "number") && this.permissions.has(id),
      "permission expired",
    );
    const params = object(request.params);
    check(params.sessionId === this.session, "permission session mismatch");
    const chosen = array(params.options)
      .map(object)
      .find((row) => row.kind === (accepted ? "allow_once" : "reject_once"));
    check(chosen, "permission option unavailable");
    this.permissions.delete(id);
    this.rpc.write({
      id,
      result: { outcome: { outcome: "selected", optionId: string(chosen.optionId) } },
    });
  }
  cancel(): void {
    this.cancelled = true;
    for (const wake of this.cancelWaiters) wake();
    this.cancelWaiters.clear();
    if (this.abortOnCancel) {
      try {
        this.rpc.close();
      } catch {
        /* best-effort abort of in-flight restart/initialize RPC */
      }
    }
    if (!this.active?.ids.size) return;
    if (this.promptTimeout !== null) {
      this.sendCancellation();
      return;
    }
    // Each RPC needs its cancellation deadline, but session/cancel covers all of them.
    let sent = false;
    for (const id of this.active.ids) {
      this.rpc.cancel(id, () => {
        if (!sent) this.sendCancellation();
        sent = true;
      });
    }
  }
  private sendCancellation(): void {
    for (const id of this.permissions)
      this.rpc.write({ id, result: { outcome: { outcome: "cancelled" } } });
    this.permissions.clear();
    this.rpc.write({ method: "session/cancel", params: { sessionId: this.session } });
  }
  close(): void {
    this.permanentlyClosed = true;
    for (const wake of this.cancelWaiters) wake();
    this.cancelWaiters.clear();
    this.permissions.clear();
    if (this.supportsSessionClose && this.session && this.alive()) {
      try {
        this.rpc.write({ method: "session/close", params: { sessionId: this.session } });
      } catch {
        /* best-effort shutdown */
      }
    }
    this.rpc.close();
    for (const dying of this.dyingRpcs) {
      try {
        dying.close();
      } catch {
        /* best-effort shutdown of replaced RPCs */
      }
    }
  }
}
