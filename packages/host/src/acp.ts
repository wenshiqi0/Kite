import { existsSync } from "node:fs";
import { hostname } from "node:os";
import { isAbsolute, join } from "node:path";
import { parseArgs } from "node:util";
import {
  acpToken,
  connectPeer,
  createTokenServerAuthenticator,
  defaultAuthRegistry,
  formatUrlHost,
  type Peer,
  type PeerCatalog,
  type ServerAuthResolveOptions,
} from "@kite/auth";
import { proc, resolveKiteNodeBinary, userManagerCgroup } from "@kite/platform/resources";
import {
  array,
  boolean,
  boundedString,
  CHAT_PROVIDERS,
  check,
  DELEGATION_POLICIES,
  type DelegationPolicy,
  delegationPolicy,
  isChatProvider,
  isManagedProvider,
  type Json,
  json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  REMOTE_SESSION_STATES,
  type RpcMessage,
  RUNTIME_DEFAULTS,
  SESSION_ID,
  type SessionRecord,
  sessionParent,
  string,
  UUID,
} from "@kite/protocol";
import {
  ACP_MAX_PLACEMENT_PEERS,
  ACP_MAX_WAIT_SESSIONS,
  ACP_MESSAGE_LIMIT,
  ACP_PLACEMENT_METHOD,
  ACP_QUEUE_LIMIT,
  ACP_READ_LIMIT,
  ACP_READ_MAX_RECENT_TURNS,
  acpLimit,
  acpMessage,
  acpSessionId,
} from "@kite/protocol/acp";
import { kiteAcpConnector } from "@kite/providers/acp";
import { catalogRead } from "@kite/providers/catalog";
import {
  backendRpc,
  codexConfigApprovalPolicy,
  readCodexTurnApprovalPolicy,
  readRegistry,
  registryPath,
} from "@kite/providers/codex";
import { harnessDirectory, providers } from "@kite/providers/harness";
import { home, input, lines, readJson, run } from "@kite/runtime";
import { type AcpClient, serveAcp } from "@kite/runtime/acp";
import { optionalObject } from "@kite/runtime/socket";

export { acpToken, connectPeer, type Peer };

const authRegistry = defaultAuthRegistry();

/** One-time Linux capability probe enabling native `kite-node exec-harness` for daemon lifetime. */
export async function probeNativeExecHarness(
  options: {
    node?: string | undefined;
    nodeSocket?: string | undefined;
    env?: NodeJS.ProcessEnv;
    platform?: NodeJS.Platform;
  } = {},
): Promise<boolean> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  if (platform !== "linux" || env.KITE_NODE_EXEC_HARNESS !== undefined) return false;
  const node = options.node ?? env.KITE_ACP_NODE;
  const nodeSocket = options.nodeSocket ?? env.KITE_ACP_NODE_SOCKET;
  const candidate = node && isAbsolute(node) ? node : resolveKiteNodeBinary(env);
  if (!existsSync(candidate)) return false;
  try {
    const probe = await run([candidate, "--version"], {
      timeout: 1500,
      limit: 8192,
      allowFailure: true,
    });
    if (probe.code === 0) {
      const info = object(parse(probe.stdout.toString()));
      if (info.execHarnessApi === 1) {
        env.KITE_NODE_EXEC_HARNESS = "1";
        env.KITE_NODE_BIN = candidate;
        if (nodeSocket && isAbsolute(nodeSocket) && !env.KITE_NODE_SOCKET) {
          env.KITE_NODE_SOCKET = nodeSocket;
        }
        return true;
      }
    }
  } catch {
    /* fall back to Bun resources exec-harness */
  }
  return false;
}

function writeWire(stream: NodeJS.WriteStream, value: Json | RpcMessage): void {
  const line = `${JSON.stringify(value)}\n`;
  check(
    Buffer.byteLength(line) + stream.writableLength <= ACP_QUEUE_LIMIT,
    "ACP stdio output is backpressured",
  );
  stream.write(line);
}
async function resolvePeer(
  catalog: PeerCatalog,
  name: string,
  signal?: AbortSignal,
): Promise<Peer> {
  return authRegistry.resolvePeer(catalog, name, signal);
}

export class AcpRpc {
  private client?: AcpClient;
  private nextId = 0;
  private disconnect = new AbortController();
  private pending = new Map<
    number,
    { resolve(value: Json): void; reject(error: Error): void; timer: ReturnType<typeof setTimeout> }
  >();
  constructor(
    private receive: (message: RpcMessage, reply: (result: Json) => void) => void = () => {},
  ) {}
  async connect(target: Peer): Promise<void> {
    this.client = await connectPeer(
      target,
      (message) => {
        if (!message.method && typeof message.id === "number") {
          const pending = this.pending.get(message.id);
          if (!pending) return;
          this.pending.delete(message.id);
          clearTimeout(pending.timer);
          if (message.error) pending.reject(new Error(message.error.message));
          else pending.resolve(message.result ?? {});
        } else {
          const id = message.id;
          this.receive(message, (result) => {
            check(id !== undefined, "cannot reply to a notification");
            this.client?.send({ id, result });
          });
        }
      },
      this.disconnect.signal,
    );
    if (this.disconnect.signal.aborted) this.client.close();
    void this.client.closed.then(() =>
      this.rejectPending("ACP disconnected; submitted work is not replayed"),
    );
  }
  private rejectPending(message: string): void {
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(new Error(message));
    }
    this.pending.clear();
  }
  call(method: string, params: Json, timeout = 40000): Promise<Json> {
    const id = ++this.nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error("ACP request timed out; inspect the remote session before resubmitting"));
      }, timeout);
      this.pending.set(id, { resolve, reject, timer });
      try {
        check(this.client, "ACP is not connected");
        this.client.send({ id, method, params });
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }
  notify(method: string, params: Json): void {
    this.client?.send({ method, params });
  }
  close(): void {
    this.disconnect.abort();
    this.client?.close();
    this.rejectPending("ACP client closed");
  }
}

export interface AcpTaskOptions {
  peer: Peer;
  cwd: string;
  prompt: string;
  sessionId?: string | undefined;
  provider?: string | undefined;
  expectedRevision?: string | undefined;
  allowCommands?: string[];
  signal?: AbortSignal;
  detachSignal?: AbortSignal;
  event?(message: RpcMessage): void;
}
/** A task always names its target. Only exact, explicitly supplied commands get one-use approval. */
export async function acpTask(options: AcpTaskOptions): Promise<Json> {
  let replyBytes = 0,
    submitted = false,
    activeSession = "";
  let cancelTimer: ReturnType<typeof setTimeout> | undefined;
  const replies: string[] = [],
    rpc = new AcpRpc((message, reply) => {
      options.event?.(message);
      if (message.method === "session/update") {
        const update = optionalObject(optionalObject(message.params).update);
        if (update.sessionUpdate === "agent_message_chunk") {
          const content = optionalObject(update.content);
          if (content.type !== "text") return;
          const text = string(content.text);
          replyBytes += Buffer.byteLength(text);
          check(replyBytes <= ACP_MESSAGE_LIMIT, "remote reply exceeds task result limit");
          replies.push(text);
        }
      } else if (message.method === "session/request_permission") {
        if (!submitted) return;
        const params = optionalObject(message.params),
          tool = optionalObject(params.toolCall),
          raw = optionalObject(tool.rawInput),
          approved =
            !options.signal?.aborted &&
            options.allowCommands?.includes(optionalString(raw.command)) === true &&
            raw.cwd === options.cwd,
          choices = array(params.options).map(object),
          choice = choices.find((row) => row.kind === (approved ? "allow_once" : "reject_once"));
        reply(
          choice
            ? { outcome: { outcome: "selected", optionId: string(choice.optionId) } }
            : { outcome: { outcome: "cancelled" } },
        );
      }
    });
  const detach = () => rpc.close();
  const cancel = () => {
    try {
      if (submitted && activeSession) rpc.notify("session/cancel", { sessionId: activeSession });
      else rpc.close();
    } catch {
      rpc.close();
    }
    cancelTimer = setTimeout(() => rpc.close(), 5000);
  };
  check(
    !options.signal?.aborted && !options.detachSignal?.aborted,
    "ACP task was cancelled before connection",
  );
  options.signal?.addEventListener("abort", cancel, { once: true });
  options.detachSignal?.addEventListener("abort", detach, { once: true });
  try {
    await rpc.connect(options.peer);
    check(
      !options.signal?.aborted && !options.detachSignal?.aborted,
      "ACP task cancelled before initialization",
    );
    await rpc.call("initialize", {
      protocolVersion: 1,
      clientInfo: { name: "kite-task", version: "1" },
      clientCapabilities: {},
    });
    const session = object(
        await rpc.call(
          options.sessionId ? "session/resume" : "session/new",
          {
            ...(options.sessionId ? { sessionId: options.sessionId } : {}),
            cwd: options.cwd,
            mcpServers: [],
            _meta: { kite: { provider: options.provider || "codex" } },
          },
          90_000,
        ),
      ),
      sessionId = string(session.sessionId);
    check(
      !options.signal?.aborted && !options.detachSignal?.aborted,
      "ACP task cancelled before submission",
    );
    activeSession = sessionId;
    options.event?.({ method: "_kite/session-attached", params: { sessionId } });
    submitted = true;
    const result = await rpc.call(
      "session/prompt",
      {
        sessionId,
        prompt: [{ type: "text", text: options.prompt }],
        ...(options.expectedRevision
          ? { _meta: { kite: { expectedRevision: options.expectedRevision } } }
          : {}),
      },
      10 * 60_000 + 5000,
    );
    return { sessionId, result, text: replies.join("") };
  } catch (error) {
    if (activeSession)
      throw new Error(
        `${error instanceof Error ? error.message : "ACP task failed"}; remote session: ${activeSession}`,
      );
    throw error;
  } finally {
    if (cancelTimer) clearTimeout(cancelTimer);
    options.signal?.removeEventListener("abort", cancel);
    options.detachSignal?.removeEventListener("abort", detach);
    rpc.close();
  }
}

const textField = { type: "string" };
const boolField = { type: "boolean" };
const peerField = { peer: textField };
const targetFields = { ...peerField, sessionId: textField };
const choices = (...values: string[]) => ({ type: "string", enum: values });
const items = (schema: Json, maxItems: number) => ({ type: "array", items: schema, maxItems });
const limit = (maximum: number, minimum = 0) => ({ type: "integer", minimum, maximum });
const schema = (required: string[], properties: ObjectValue) => ({
  type: "object",
  additionalProperties: false,
  required,
  properties,
});
const selectionFields = {
  model: {
    ...textField,
    description:
      "Optional base model ID (pass thinking/reasoning level via effort; combined model-effort IDs are also accepted).",
  },
  effort: {
    ...textField,
    description: "Optional reasoning/thinking effort level (e.g. low, medium, high, xhigh, max).",
  },
  serviceTier: textField,
  policy: choices(...DELEGATION_POLICIES),
};
const operations = {
  spawn: {
    method: "session/new",
    description:
      "Create a session under the verified Kite parent, an explicitly supplied parent, or as a top-level standalone session (`standalone: true`). Omit peer to choose by capacity; omit provider/model/effort to use Kite's runtime subtask defaults. For delegated children, the direct parent handles questions and manual reviews. Verified local Kite callers retain their permission tier (`human_in_the_loop`, `auto`, or `strict`) for standalone sessions with `spawnedBy` provenance while keeping them top-level; unverified external callers default to `strict`.",
    schema: schema(["cwd"], {
      peer: {
        ...textField,
        description: "Optional execution peer. The result identifies the selected peer.",
      },
      cwd: {
        ...textField,
        description:
          "Absolute working directory on the executing host. Must reside inside the target host's configured ACP --workspace roots (typically /home/<user>/workspace or a subdirectory, not the home root).",
      },
      provider: {
        ...choices(...CHAT_PROVIDERS),
        description: `Optional provider (defaults to ${RUNTIME_DEFAULTS.subtask.provider}).`,
      },
      title: textField,
      ...selectionFields,
      parent: schema(["machine", "sessionId"], {
        machine: textField,
        sessionId: textField,
        provider: textField,
      }),
      standalone: {
        ...boolField,
        description:
          "Set true to launch an independent top-level session (no parent binding; questions/approvals go directly to the user). Use when requested by the user or after the user agrees to split an unexpected out-of-context investigation.",
      },
      label: textField,
      role: textField,
      writeLock: boolField,
      worktreeIsolated: boolField,
    }),
  },
  send: {
    method: "_kite/session/submit",
    description: "Submit one turn. Query status after uncertain delivery before sending again.",
    schema: schema(["peer", "sessionId", "prompt"], {
      ...targetFields,
      ...selectionFields,
      prompt: textField,
      attachments: items(textField, 63),
      expectedRevision: textField,
      allowCommands: items(textField, 16),
      waitMs: limit(30_000),
    }),
  },
  answer: {
    method: "_kite/session/answer",
    description:
      "Answer a direct child's pending question. Use pendingInteraction.questionId and one answer per field in order (newline-separated selections for multi-select). Resolve from context when confident. If uncertain, ask in your own session first. Cannot approve tools.",
    schema: schema(["peer", "sessionId", "questionId", "answers"], {
      ...targetFields,
      questionId: textField,
      answers: items(textField, 12),
    }),
  },
  decide: {
    method: "_kite/session/decide",
    description:
      "Resolve one pending approval from your direct child. Check pendingInteraction.details and choose an offered one-time decision using approvalId. Stay within your authority. If unsure or additional authorization is needed, ask in your own session first and relay the decision.",
    schema: schema(["peer", "sessionId", "approvalId", "decision"], {
      ...targetFields,
      approvalId: textField,
      decision: choices("accept", "decline"),
    }),
  },
  status: {
    method: "_kite/session/status",
    description:
      "Query the owner's turn and pending interaction. Handle child questions with kite_session_answer and manual reviews with kite_session_decide.",
    schema: schema(["peer", "sessionId"], targetFields),
  },
  read: {
    method: "_kite/session/read",
    description:
      "Read a bounded public reply and tool summaries for a session (supports completed, crashed/incomplete, and in-progress turns, including sessions outside configured workspaces). Pass recentTurns (1-16) for multi-turn handoff context instead of SSHing to inspect remote transcripts.",
    schema: schema(["peer", "sessionId"], {
      ...targetFields,
      turnId: {
        ...textField,
        description: "Optional specific turn ID. Mutually exclusive with recentTurns.",
      },
      recentTurns: {
        ...limit(ACP_READ_MAX_RECENT_TURNS, 1),
        description:
          "Optional number of recent chronological turns (1-16, including user prompts and assistant replies) for cross-machine context recovery or handoff. Mutually exclusive with turnId.",
      },
      maxBytes: limit(ACP_READ_LIMIT, 1),
      includeToolSummaries: boolField,
    }),
  },
  list: {
    method: "session/list",
    description:
      "List one page of sessions sorted by most recently updated first (includes read-only visibility into sessions outside configured workspaces). Use query to filter by title, preview, cwd, label, role, or ID instead of SSHing to run `kite sessions`.",
    schema: schema(["peer"], {
      ...peerField,
      query: {
        ...textField,
        description:
          "Optional case-insensitive substring filter matching session title, preview, cwd, label, role, or ID.",
      },
      parentSessionId: textField,
      parentMachine: textField,
      label: textField,
      states: items(choices(...REMOTE_SESSION_STATES), 6),
      includeArchived: boolField,
      cursor: textField,
    }),
  },
  wait: {
    method: "_kite/session/wait_any",
    description:
      "Wait for a target to finish or need input. Handle child requests with kite_session_answer or kite_session_decide. Escalate uncertainty in your own session.",
    schema: schema(["targets"], {
      targets: items(
        schema(["peer", "sessionId"], { ...targetFields, since: textField }),
        ACP_MAX_WAIT_SESSIONS,
      ),
      timeoutMs: limit(60_000),
    }),
  },
  cancel: {
    method: "session/cancel",
    description: "Explicitly interrupt the target's active turn.",
    schema: schema(["peer", "sessionId"], targetFields),
  },
  release: {
    method: "_kite/session/release",
    description: "Archive and release an owner with durable history.",
    schema: schema(["peer", "sessionId"], { ...targetFields, forceCancel: boolField }),
  },
};
type Operation = keyof typeof operations;
function operation(value: unknown): Operation | undefined {
  return (Object.keys(operations) as Operation[]).find((key) => key === value);
}

async function controlPeer(
  target: Peer,
  signal: AbortSignal,
  method: string,
  params: Json,
  timeout = 40_000,
) {
  const rpc = new AcpRpc();
  const close = () => rpc.close();
  signal.throwIfAborted();
  signal.addEventListener("abort", close, { once: true });
  try {
    await rpc.connect(target);
    const hello = object(
      await rpc.call("initialize", {
        protocolVersion: 1,
        clientInfo: { name: "kite-session-control", version: "2" },
        clientCapabilities: {},
      }),
    );
    const capability = optionalObject(optionalObject(hello._meta).kite);
    check(capability.controlPlaneVersion === 2, "peer does not advertise Kite session control v2");
    if (method === operations.answer.method || method === operations.decide.method)
      check(
        Array.isArray(capability.controlMethods) && capability.controlMethods.includes(method),
        "peer gateway needs updating to resolve child requests",
      );
    if (method === ACP_PLACEMENT_METHOD)
      check(
        Array.isArray(capability.controlMethods) && capability.controlMethods.includes(method),
        "peer does not advertise resource placement",
      );
    signal.throwIfAborted();
    return await rpc.call(method, params, timeout);
  } finally {
    signal.removeEventListener("abort", close);
    rpc.close();
  }
}

async function defaultPeer(
  catalog: PeerCatalog,
  provider: string,
  cwd: string,
  signal: AbortSignal,
) {
  check(isAbsolute(cwd) && !cwd.split("/").includes(".."), "invalid absolute ACP path");
  const candidates = await authRegistry.discoverPeers(catalog, ACP_MAX_PLACEMENT_PEERS, signal);
  check(
    candidates.length > 0 && candidates.length <= ACP_MAX_PLACEMENT_PEERS,
    "resource placement requires 1 to 16 configured peers; specify a peer directly",
  );
  const probe = AbortSignal.any([signal, AbortSignal.timeout(15_000)]);
  const ranked = (
    await Promise.all(
      candidates.map(async ({ name, target }) => {
        try {
          const result = object(
            await controlPeer(target, probe, ACP_PLACEMENT_METHOD, { provider, cwd }, 3_000),
          );
          if (result.score === null) return undefined;
          return { name, target, score: acpLimit(result.score, -1, 10_000) };
        } catch {
          // An unavailable or ineligible peer must not prevent selection of another.
          return undefined;
        }
      }),
    )
  ).filter((entry) => entry !== undefined);
  signal.throwIfAborted();
  ranked.sort((left, right) => left.score - right.score);
  const preferred = ranked[0];
  check(preferred, "no eligible ACP peer has a fresh resource sample; specify a peer directly");
  return preferred;
}

async function waitAny(catalog: PeerCatalog, args: ObjectValue, signal: AbortSignal) {
  const targets = array(args.targets).map(object);
  check(targets.length > 0 && targets.length <= ACP_MAX_WAIT_SESSIONS, "invalid wait target count");
  const groups = new Map<string, { sessionIds: string[]; since: ObjectValue }>();
  for (const target of targets) {
    const name = string(target.peer),
      id = acpSessionId(target.sessionId);
    const group = groups.get(name) ?? { sessionIds: [], since: {} };
    check(!group.sessionIds.includes(id), "duplicate wait target");
    group.sessionIds.push(id);
    if (target.since !== undefined) group.since[id] = boundedString(target.since, 128);
    groups.set(name, group);
  }
  const timeoutMs = acpLimit(args.timeoutMs, 60_000, 60_000);
  const stop = new AbortController(),
    combined = AbortSignal.any([signal, stop.signal]);
  const jobs = [...groups].map(async ([name, group]) => {
    const target = await resolvePeer(catalog, name, combined);
    const result = object(
      await controlPeer(
        target,
        combined,
        operations.wait.method,
        {
          ...group,
          timeoutMs,
        },
        timeoutMs + 15_000,
      ),
    );
    return { peer: name, result };
  });
  try {
    // A timeout/error on one peer must not mask an available result on another.
    const first = await Promise.any(
      jobs.map(async (job) => {
        const answer = await job;
        check(answer.result.timedOut === false, "wait timed out");
        return answer;
      }),
    ).catch(() => undefined);
    if (first) return { ...first.result, peer: first.peer };
    signal.throwIfAborted();
    const settled = await Promise.allSettled(jobs);
    const sessions: Json[] = [],
      errors: Json[] = [];
    for (const [index, item] of settled.entries()) {
      if (item.status === "fulfilled") {
        const { peer: name, result } = item.value;
        for (const session of array(result.sessions))
          sessions.push({ ...object(session), peer: name });
      } else {
        const name = [...groups.keys()][index];
        errors.push({
          peer: name,
          message: item.reason instanceof Error ? item.reason.message : "peer wait failed",
        });
      }
    }
    if (errors.length === groups.size) throw new Error(String(object(errors[0]).message));
    return { timedOut: true, sessions, ...(errors.length ? { errors } : {}) };
  } finally {
    stop.abort();
  }
}

interface SpawnContext {
  parent?: ObjectValue;
  spawnedBy?: ObjectValue;
  defaultPolicy: DelegationPolicy;
  verifiedLocal: boolean;
  parentStrict: boolean;
  parentAuto: boolean;
}

async function inspectLiveAutoPermission(caller: SessionRecord): Promise<boolean | undefined> {
  if (
    isManagedProvider(caller.provider) &&
    caller.reference?.source === "kite:harness" &&
    caller.reference.kind === "id"
  ) {
    try {
      const dir = harnessDirectory(caller.reference.value);
      const statePath = join(dir, "state.json");
      if (existsSync(statePath)) {
        const state = object(readJson(statePath));
        const settings = optionalObject(state.session_settings);
        if (
          (caller.provider === "antigravity" || caller.provider === "pi") &&
          typeof settings.tool_permission === "string"
        ) {
          return settings.tool_permission === "turbo";
        }
        if (caller.provider === "ply" && typeof settings.approval_mode === "string") {
          return settings.approval_mode === "bypass" || settings.approval_mode === "auto";
        }
      }
      if (caller.provider === "antigravity" || caller.provider === "pi") {
        const nativePath = join(dir, "native.json");
        if (existsSync(nativePath)) {
          const saved = object(readJson(nativePath));
          if (typeof saved.toolPermission === "string") {
            return saved.toolPermission === "turbo";
          }
        }
      }
    } catch {
      return false;
    }
    return undefined;
  }
  if (caller.provider === "codex" && caller.reference?.kind === "id") {
    const threadId = caller.reference.value;
    if (!UUID.test(threadId)) return false;
    let turnOverride: string | undefined;
    try {
      turnOverride = readCodexTurnApprovalPolicy(caller.pane_id, threadId);
    } catch {
      return false;
    }
    if (turnOverride !== undefined) return turnOverride === "never";
    if (caller.delegation?.policy === "auto" || caller.delegation?.policy === "isolated_auto") {
      return true;
    }
    if (caller.pane_id && existsSync(registryPath(caller.pane_id))) {
      try {
        readRegistry(caller.pane_id);
        const config = optionalObject(
          object(await backendRpc(caller.pane_id, "config/read", {}, 2000)).config,
        );
        if (typeof config.approval_policy === "string") {
          return config.approval_policy === "never";
        }
      } catch {
        /* fall back to host Codex config when app-server is unreachable */
      }
    }
    return codexConfigApprovalPolicy() === "never";
  }
  return undefined;
}

async function inspectParentAutoPermission(caller: SessionRecord): Promise<boolean> {
  if (caller.delegation?.policy === "strict") return false;
  const live = await inspectLiveAutoPermission(caller);
  if (live !== undefined) return live;
  return caller.delegation?.policy === "auto" || caller.delegation?.policy === "isolated_auto";
}

async function verifiedCaller(managed: string | undefined, codex: string | undefined) {
  const unresolved = "Could not verify the active Kite parent in the local session catalog.";
  check(managed === undefined ? UUID.test(codex ?? "") : SESSION_ID.test(managed), unresolved);
  const { sessions } = await catalogRead();
  const matches = sessions.filter(
    (row) =>
      !row.archived &&
      row.reference?.kind === "id" &&
      row.reference.agent === row.provider &&
      (managed === undefined
        ? row.provider === "codex" && row.reference.value === codex
        : isManagedProvider(row.provider) &&
          row.reference.source === "kite:harness" &&
          row.id === managed),
  );
  const caller = matches[0];
  check(matches.length === 1 && caller, unresolved);
  const parent = sessionParent({
    machine: process.env.KITE_ACP_MACHINE || hostname(),
    sessionId: caller.id,
    provider: caller.provider,
  });
  return { caller, parent };
}

async function spawnParent(args: ObjectValue): Promise<SpawnContext> {
  const standalone = args.standalone === undefined ? false : boolean(args.standalone);
  const managed = process.env.KITE_SESSION_ID;
  const codex = process.env.CODEX_THREAD_ID;
  if (standalone) {
    check(args.parent === undefined, "standalone and parent are mutually exclusive");
    if (managed === undefined && codex === undefined) {
      return {
        defaultPolicy: "strict",
        verifiedLocal: false,
        parentStrict: false,
        parentAuto: false,
      };
    }
    const { caller, parent: callerRef } = await verifiedCaller(managed, codex);
    const parentStrict = caller.delegation?.policy === "strict";
    const parentAuto = !parentStrict && (await inspectParentAutoPermission(caller));
    return {
      spawnedBy: { ...callerRef },
      defaultPolicy: parentStrict ? "strict" : parentAuto ? "auto" : "human_in_the_loop",
      verifiedLocal: true,
      parentStrict,
      parentAuto,
    };
  }
  const explicit = args.parent === undefined ? undefined : sessionParent(args.parent);
  if (managed === undefined && codex === undefined) {
    check(
      explicit,
      "Kite caller context unavailable. Run from a Kite session, supply an external parent, or explicitly request a standalone session.",
    );
    // An external parent reference is not a verified local caller or authorization grant.
    return {
      parent: { ...explicit },
      defaultPolicy: "strict",
      verifiedLocal: false,
      parentStrict: false,
      parentAuto: false,
    };
  }
  const { caller, parent } = await verifiedCaller(managed, codex);
  check(
    !explicit ||
      (explicit.machine === parent.machine &&
        explicit.sessionId === parent.sessionId &&
        (explicit.provider === undefined || explicit.provider === parent.provider)),
    "Explicit parent does not match the active Kite session",
  );
  const parentStrict = caller.delegation?.policy === "strict";
  const parentAuto = !parentStrict && (await inspectParentAutoPermission(caller));
  return {
    parent: { ...parent },
    defaultPolicy: parentStrict ? "strict" : parentAuto ? "auto" : "human_in_the_loop",
    verifiedLocal: true,
    parentStrict,
    parentAuto,
  };
}

async function sessionControl(
  catalog: PeerCatalog,
  action: Operation,
  args: ObjectValue,
  signal: AbortSignal,
): Promise<Json> {
  const entry = operations[action];
  check(
    Object.keys(args).every((key) => Object.hasOwn(entry.schema.properties, key)),
    "unknown session control argument",
  );
  if (action === "wait") return waitAny(catalog, args, signal);
  const { peer: name, ...params } = args;
  if (action === "spawn") {
    const {
      cwd,
      title,
      provider,
      model,
      effort,
      serviceTier,
      role,
      label,
      policy,
      writeLock,
      worktreeIsolated,
    } = params;
    const resolvedProvider = provider === undefined ? RUNTIME_DEFAULTS.subtask.provider : provider;
    check(isChatProvider(resolvedProvider), "invalid remote provider");
    const requestedPolicy = policy === undefined ? undefined : delegationPolicy(policy);
    const { parent, spawnedBy, defaultPolicy, verifiedLocal, parentStrict, parentAuto } =
      await spawnParent(params);
    const resolvedPolicy = requestedPolicy ?? defaultPolicy;
    check(
      !parentStrict || (resolvedPolicy !== "auto" && resolvedPolicy !== "isolated_auto"),
      `Strict parent session cannot escalate child policy to ${resolvedPolicy}`,
    );
    check(
      resolvedPolicy !== "auto" || (verifiedLocal && parentAuto),
      'Automatic policy "auto" requires a verified local parent with active Turbo/Full-Auto permission',
    );
    const inheritedFromParent =
      verifiedLocal && parentAuto && resolvedPolicy === "auto" ? true : undefined;
    const directory = string(cwd);
    const destination =
      name === undefined
        ? await defaultPeer(catalog, resolvedProvider, boundedString(directory, 4096), signal)
        : { name: string(name), target: await resolvePeer(catalog, string(name), signal) };
    try {
      const result = await controlPeer(
        destination.target,
        signal,
        entry.method,
        {
          cwd: directory,
          mcpServers: [],
          _meta: {
            kite: {
              controlPlaneVersion: 2,
              provider: resolvedProvider,
              title,
              model,
              effort,
              serviceTier,
              delegation: {
                policy: resolvedPolicy,
                ...(inheritedFromParent ? { inheritedFromParent: true } : {}),
                role,
                parent,
                ...(spawnedBy ? { spawnedBy } : {}),
                label,
                writeLock,
                worktreeIsolated,
              },
            },
          },
        },
        90_000,
      );
      return json({ ...object(result), peer: destination.name });
    } catch (error) {
      const message = error instanceof Error ? error.message : "unknown spawn error";
      throw new Error(`ACP spawn on ${destination.name}: ${message}`, { cause: error });
    }
  }
  const target = await resolvePeer(catalog, string(name), signal);
  if (action === "list") {
    const { cursor, ...filters } = params;
    return controlPeer(target, signal, entry.method, { cursor, _meta: { kite: filters } });
  }
  acpSessionId(params.sessionId);
  if (action === "answer" || action === "decide") {
    const { parent } = await verifiedCaller(
      process.env.KITE_SESSION_ID,
      process.env.CODEX_THREAD_ID,
    );
    return controlPeer(target, signal, entry.method, { ...params, parent: { ...parent } }, 125_000);
  }
  if (action === "send") {
    const { prompt, attachments, ...fields } = params;
    const text = string(prompt);
    const links = attachments === undefined ? [] : array(attachments).map(string);
    check((text.trim() || links.length) && links.length <= 63, "invalid session prompt");
    return controlPeer(
      target,
      signal,
      entry.method,
      {
        ...fields,
        prompt: [{ type: "text", text }, ...links.map((uri) => ({ type: "resource_link", uri }))],
      },
      125_000,
    );
  }
  return controlPeer(target, signal, entry.method, params);
}

const toolName = (action: Operation) => `kite_session_${action === "wait" ? "wait_any" : action}`;
const controlTools = (Object.keys(operations) as Operation[]).map((action) => ({
  name: toolName(action),
  description: operations[action].description,
  inputSchema: operations[action].schema,
  annotations: {
    readOnlyHint: ["status", "read", "list", "wait"].includes(action),
    idempotentHint: !["spawn", "send", "answer", "decide"].includes(action),
    openWorldHint: true,
  },
}));
function mcpOperation(name: unknown) {
  return (Object.keys(operations) as Operation[]).find((key) => toolName(key) === name);
}
function mcpBucket(request: RpcMessage) {
  const action = mcpOperation(optionalObject(request.params).name);
  if (action === "wait") return "wait";
  if (action === "cancel") return "cancel";
  if (action === "status" || action === "read" || action === "list") return "read";
  return request.method === "tools/call" ? "write" : "meta";
}

async function mcp(catalog: PeerCatalog): Promise<void> {
  let initialized = false,
    closed = false;
  const detach = new AbortController(),
    running = new Map<
      string | number,
      { cancel: AbortController; done: Promise<void>; bucket: string }
    >();
  const output = (id: string | number, result: Json) => {
    if (closed) return;
    const line = `${JSON.stringify({ jsonrpc: "2.0", id, result })}\n`;
    check(
      Buffer.byteLength(line) + process.stdout.writableLength <= ACP_QUEUE_LIMIT,
      "MCP output is backpressured",
    );
    process.stdout.write(line);
  };
  const handle = async (request: RpcMessage, signal: AbortSignal): Promise<Json> => {
    const params = optionalObject(request.params);
    if (request.method === "ping") return {};
    if (request.method === "initialize") {
      check(!initialized, "MCP connection already initialized");
      initialized = true;
      return {
        protocolVersion: "2024-11-05",
        serverInfo: { name: "kite-acp", version: "1" },
        capabilities: { tools: {} },
        instructions:
          "Use kite_session_* for every new remote task, including short tasks. Also use kite_session_list, kite_session_status, and kite_session_read (pass recentTurns for multi-turn handoff or read live/crashed turns) to inspect or recover cross-machine sessions instead of reading remote session catalogs or transcripts over SSH. kite_session_spawn binds the active Kite parent automatically for in-scope subtasks (leave parent unset; pass a cwd inside the target host's configured --workspace roots). Pass standalone: true to launch a top-level independent session (with spawnedBy provenance, no parent binding, and user-routed Inbox approvals/questions) when requested by the user or after proactively confirming with the user to split an unexpected out-of-context investigation. Recover and search with kite_session_list (supports query and newest-first ordering), submit with kite_session_send, and inspect with kite_session_status, kite_session_wait_any, and kite_session_read. Use kite_session_answer for waiting_question and kite_session_decide for waiting_approval on direct children. The direct parent handles both, asks in its own session only when uncertain or missing authority, then relays the result to the child. kite_remote_task is reserved for existing automation. If a peer lacks session control v2, report that its gateway needs updating.",
      };
    }
    check(initialized, "initialize MCP first");
    if (request.method === "tools/list")
      return {
        tools: [
          ...controlTools,
          {
            name: "kite_remote_task",
            description:
              "Deprecated. Reserved for existing automation. For any new remote task, use kite_session_spawn or kite_session_list, then kite_session_send and kite_session_read.",
            inputSchema: {
              type: "object",
              additionalProperties: false,
              required: ["peer", "cwd", "prompt"],
              properties: {
                peer: { type: "string" },
                cwd: { type: "string" },
                prompt: { type: "string" },
                sessionId: { type: "string" },
                provider: { type: "string", enum: [...CHAT_PROVIDERS] },
                expectedRevision: { type: "string" },
                allowCommands: {
                  type: "array",
                  maxItems: 16,
                  items: { type: "string" },
                  description:
                    "Exact commands explicitly authorized for this task; all other permissions are rejected.",
                },
              },
            },
            annotations: {
              readOnlyHint: false,
              destructiveHint: true,
              idempotentHint: false,
              openWorldHint: true,
            },
          },
        ],
      };
    check(request.method === "tools/call", "unknown ACP tool");
    const args = optionalObject(params.arguments);
    const action = mcpOperation(params.name);
    const value = action
      ? await sessionControl(catalog, action, args, AbortSignal.any([signal, detach.signal]))
      : await (async () => {
          check(params.name === "kite_remote_task", "unknown ACP tool");
          const commands =
            args.allowCommands === undefined ? [] : array(args.allowCommands).map(string);
          check(commands.length <= 16, "too many command authorizations");
          const taskSignal = AbortSignal.any([signal, detach.signal]);
          return acpTask({
            peer: await resolvePeer(catalog, string(args.peer), taskSignal),
            cwd: string(args.cwd),
            prompt: string(args.prompt),
            sessionId: optionalString(args.sessionId) || undefined,
            provider: optionalString(args.provider) || "codex",
            expectedRevision: optionalString(args.expectedRevision) || undefined,
            allowCommands: commands,
            signal,
            detachSignal: detach.signal,
          });
        })();
    return {
      content: [{ type: "text", text: JSON.stringify(value) }],
      structuredContent: value,
      isError: false,
    };
  };
  try {
    for await (const line of lines(Bun.stdin.stream(), ACP_MESSAGE_LIMIT)) {
      const request = acpMessage(parse(line)),
        params = optionalObject(request.params),
        id = request.id;
      if (id === undefined || id === null) {
        if (request.method === "notifications/cancelled") {
          const target = params.requestId;
          if (typeof target === "string" || typeof target === "number")
            running.get(target)?.cancel.abort();
        }
        continue;
      }
      const bucket = mcpBucket(request);
      if ([...running.values()].filter((job) => job.bucket === bucket).length >= 4) {
        output(id, {
          content: [{ type: "text", text: "Remote session request concurrency limit reached" }],
          isError: true,
        });
        continue;
      }
      check(!running.has(id), "duplicate MCP request identity");
      const cancel = new AbortController(),
        done = handle(request, cancel.signal)
          .then((result) => output(id, result))
          .catch((error) =>
            output(id, {
              content: [
                {
                  type: "text",
                  text: error instanceof Error ? error.message : "Remote task failed",
                },
              ],
              isError: true,
            }),
          )
          .finally(() => running.delete(id));
      running.set(id, { cancel, done, bucket });
    }
  } finally {
    closed = true;
    detach.abort();
    await Promise.allSettled([...running.values()].map((job) => job.done));
  }
}

export async function acpMain(argv: string[]): Promise<void> {
  const action = argv[0],
    { values, positionals } = parseArgs({
      args: argv.slice(1),
      strict: true,
      allowPositionals: false,
      options: {
        port: { type: "string" },
        auth: { type: "string" },
        "allow-tailscale-login": { type: "string", multiple: true },
        "allow-tailscale-tag": { type: "string", multiple: true },
        "tailscale-socket": { type: "string" },
        workspace: { type: "string", multiple: true },
        "token-file": { type: "string" },
        "terminal-path": { type: "string" },
        provider: { type: "string" },
        peers: { type: "string" },
        peer: { type: "string" },
        cwd: { type: "string" },
        session: { type: "string" },
        "expected-revision": { type: "string" },
        "allow-command": { type: "string", multiple: true },
        model: { type: "string" },
        effort: { type: "string" },
        "service-tier": { type: "string" },
        policy: { type: "string" },
        label: { type: "string" },
        role: { type: "string" },
        title: { type: "string" },
        "parent-machine": { type: "string" },
        "parent-session": { type: "string" },
        "parent-provider": { type: "string" },
        standalone: { type: "boolean" },
        "write-lock": { type: "boolean" },
        "worktree-isolated": { type: "boolean" },
        attachment: { type: "string", multiple: true },
        "wait-ms": { type: "string" },
        question: { type: "string" },
        approval: { type: "string" },
        decision: { type: "string" },
        turn: { type: "string" },
        "recent-turns": { type: "string" },
        "max-bytes": { type: "string" },
        "no-tools": { type: "boolean" },
        query: { type: "string" },
        state: { type: "string", multiple: true },
        "include-archived": { type: "boolean" },
        cursor: { type: "string" },
        target: { type: "string", multiple: true },
        "timeout-ms": { type: "string" },
        "force-cancel": { type: "boolean" },
      },
    });
  check(!positionals.length, "unexpected ACP arguments");
  const root = join(home(), ".config/kite/acp"),
    file = values.peers || join(root, "peers.json"),
    tailscaleSocket = values["tailscale-socket"] || process.env.KITE_TAILSCALE_SOCKET || undefined,
    catalog: PeerCatalog = {
      file,
      explicitFile: values.peers !== undefined,
      ...(tailscaleSocket ? { tailscaleSocket } : {}),
      discover:
        process.env.KITE_TAILSCALE_DISCOVER !== "0" &&
        (values.peers === undefined ||
          values["tailscale-socket"] !== undefined ||
          process.env.KITE_TAILSCALE_DISCOVER === "1"),
    };
  if (action === "serve") {
    if (process.platform === "linux" && process.env.KITE_AGENT_RESOURCE_CONTROL === "1") {
      try {
        const current = proc(process.pid).cgroup,
          manager = (await userManagerCgroup(current)).trim();
        check(
          manager && (current === manager || current.startsWith(`${manager}/`)),
          "ACP resource hierarchy unavailable",
        );
      } catch {
        throw new Error(
          "Run the ACP gateway as a systemd user service so workers retain the configured resource budget (systemd-run --user --collect kite acp serve ...)",
        );
      }
    }
    const explicitAuth = values.auth || process.env.KITE_ACP_AUTH || undefined;
    const authMode = explicitAuth ?? (values["token-file"] !== undefined ? "token" : "auto");
    check(
      authMode === "auto" || authMode === "token" || authRegistry.has(authMode),
      "invalid ACP auth mode",
    );
    if (authMode !== "auto" && authMode !== "token") {
      check(!values["token-file"], `--token-file cannot be combined with --auth ${authMode}`);
    }
    const explicitPort = values.port === undefined ? undefined : Number(values.port);
    if (explicitPort !== undefined) {
      check(
        Number.isInteger(explicitPort) && explicitPort >= 0 && explicitPort <= 65535,
        "invalid ACP port",
      );
    }
    const machine = process.env.KITE_ACP_MACHINE || hostname();
    check(
      values.workspace?.length &&
        (values.provider === undefined || isChatProvider(values.provider)),
      "ACP serve requires workspace roots and a supported default provider",
    );
    const newSessionProviders = (await providers())
      .map(object)
      .map((row) => optionalString(row.id))
      .filter(isChatProvider);
    const defaultProvider =
      values.provider ??
      (newSessionProviders.includes(RUNTIME_DEFAULTS.subtask.provider)
        ? RUNTIME_DEFAULTS.subtask.provider
        : (newSessionProviders[0] ?? RUNTIME_DEFAULTS.subtask.provider));
    check(
      isChatProvider(defaultProvider) && newSessionProviders.includes(defaultProvider),
      "the default ACP provider is not verified on this host",
    );
    const node = process.env.KITE_ACP_NODE;
    const nodeSocket = process.env.KITE_ACP_NODE_SOCKET;
    await probeNativeExecHarness({ node, nodeSocket });
    const connector = kiteAcpConnector({
      machine,
      workspaces: values.workspace,
      terminalPath: values["terminal-path"] || process.env.KITE_ACP_TERMINAL_PATH || "none",
      defaultProvider,
      newSessionProviders,
      ...(node && isAbsolute(node) && nodeSocket && isAbsolute(nodeSocket)
        ? {
            placement: async () => {
              const output = await run([node, "--socket", nodeSocket, "resources", "--placement"], {
                timeout: 2000,
                limit: 64,
              });
              const { score } = object(parse(output.stdout.toString()));
              return score === null ? null : acpLimit(score, -1, 10_000);
            },
          }
        : {}),
    });
    const meshResolveBase: Omit<ServerAuthResolveOptions, "bestEffort"> = {
      ...(tailscaleSocket ? { tailscaleSocket } : {}),
      ...(values["allow-tailscale-login"] ? { allowLogins: values["allow-tailscale-login"] } : {}),
      ...(values["allow-tailscale-tag"] ? { allowTags: values["allow-tailscale-tag"] } : {}),
    };
    if (authMode === "token") {
      const tokenFile = values["token-file"] || join(root, "token");
      const server = serveAcp({
        auth: createTokenServerAuthenticator(acpToken(tokenFile, true)),
        port: explicitPort ?? 0,
        connect: connector,
      });
      process.stdout.write(
        `${JSON.stringify({ machine, url: `ws://127.0.0.1:${server.port}/acp`, pid: process.pid, tokenFile })}\n`,
      );
      const stop = () => {
        server.stop(true);
        process.exit(0);
      };
      process.once("SIGTERM", stop);
      process.once("SIGINT", stop);
      return;
    }
    if (authMode === "auto") {
      const tokenFile = values["token-file"] || join(root, "token");
      const tokenServer = serveAcp({
        auth: createTokenServerAuthenticator(acpToken(tokenFile, true)),
        port: explicitPort ?? 0,
        connect: connector,
      });
      const servers = [tokenServer];
      const meshUrls: Record<string, string> = {};
      for (const provider of authRegistry.list()) {
        try {
          const resolved = await provider.resolveServerAuthenticator({
            ...meshResolveBase,
            bestEffort: true,
          });
          if (!resolved) continue;
          const meshServer = serveAcp({
            hostname: resolved.hostname,
            port: explicitPort ?? resolved.defaultPort,
            auth: resolved.authenticator,
            connect: connector,
          });
          servers.push(meshServer);
          meshUrls[provider.id] = `ws://${formatUrlHost(resolved.hostname)}:${meshServer.port}/acp`;
        } catch {
          // Best-effort mesh listeners in auto mode must not prevent loopback token startup.
        }
      }
      process.stdout.write(
        `${JSON.stringify({
          machine,
          url: `ws://127.0.0.1:${tokenServer.port}/acp`,
          pid: process.pid,
          tokenFile,
          ...(Object.keys(meshUrls).length > 0 ? { meshUrls } : {}),
        })}\n`,
      );
      const stop = () => {
        for (const server of servers) server.stop(true);
        process.exit(0);
      };
      process.once("SIGTERM", stop);
      process.once("SIGINT", stop);
      return;
    }
    const provider = authRegistry.get(authMode);
    check(provider, "invalid ACP auth mode");
    const resolved = await provider.resolveServerAuthenticator({
      ...meshResolveBase,
      bestEffort: false,
    });
    check(resolved, `ACP auth provider ${authMode} is unavailable`);
    const server = serveAcp({
      hostname: resolved.hostname,
      port: explicitPort ?? resolved.defaultPort,
      auth: resolved.authenticator,
      connect: connector,
    });
    process.stdout.write(
      `${JSON.stringify({
        machine,
        auth: authMode,
        url: `ws://${formatUrlHost(resolved.hostname)}:${server.port}/acp`,
        pid: process.pid,
      })}\n`,
    );
    const stop = () => {
      server.stop(true);
      process.exit(0);
    };
    process.once("SIGTERM", stop);
    process.once("SIGINT", stop);
    return;
  }
  if (action === "mcp") {
    await mcp(catalog);
    return;
  }
  const op = operation(action);
  if (op) {
    const args: ObjectValue = { peer: values.peer, sessionId: values.session };
    const selection = {
      model: values.model,
      effort: values.effort,
      serviceTier: values["service-tier"],
      policy: values.policy,
    };
    const numeric = (value: string | undefined) =>
      value === undefined ? undefined : Number(boundedString(value, 8));
    switch (op) {
      case "spawn":
        delete args.sessionId;
        Object.assign(args, selection, {
          cwd: values.cwd,
          provider: values.provider,
          title: values.title,
          label: values.label,
          role: values.role,
          standalone: values.standalone,
          writeLock: values["write-lock"],
          worktreeIsolated: values["worktree-isolated"],
          parent:
            values["parent-machine"] || values["parent-session"] || values["parent-provider"]
              ? {
                  machine: values["parent-machine"],
                  sessionId: values["parent-session"],
                  provider: values["parent-provider"],
                }
              : undefined,
        });
        break;
      case "send":
        Object.assign(args, selection, {
          prompt: (await input(1024 * 1024)).toString(),
          attachments: values.attachment,
          allowCommands: values["allow-command"],
          expectedRevision: values["expected-revision"],
          waitMs: numeric(values["wait-ms"]),
        });
        break;
      case "decide":
        args.approvalId = values.approval;
        args.decision = values.decision;
        break;
      case "answer":
        args.questionId = values.question;
        args.answers = array(parse((await input(1024 * 1024)).toString()));
        break;
      case "read":
        Object.assign(args, {
          turnId: values.turn,
          recentTurns: numeric(values["recent-turns"]),
          maxBytes: numeric(values["max-bytes"]),
          includeToolSummaries: values["no-tools"] ? false : undefined,
        });
        break;
      case "list":
        delete args.sessionId;
        Object.assign(args, {
          query: values.query,
          parentMachine: values["parent-machine"],
          parentSessionId: values["parent-session"],
          label: values.label,
          states: values.state,
          includeArchived: values["include-archived"],
          cursor: values.cursor,
        });
        break;
      case "wait":
        delete args.peer;
        delete args.sessionId;
        Object.assign(args, {
          targets: (
            values.target ??
            (values.peer && values.session ? [`${values.peer}/${values.session}`] : [])
          ).map((value) => {
            const [peer, sessionId, since, extra] = value.split("/");
            check(
              peer && sessionId && extra === undefined,
              "--target requires PEER/SESSION[/REVISION]",
            );
            return { peer, sessionId, since };
          }),
          timeoutMs: numeric(values["timeout-ms"]),
        });
        break;
      case "release":
        args.forceCancel = values["force-cancel"];
        break;
    }
    writeWire(
      process.stdout,
      await sessionControl(catalog, op, object(json(args)), new AbortController().signal),
    );
    return;
  }
  const target = await resolvePeer(catalog, string(values.peer));
  if (action === "task") {
    const prompt = (await input(1024 * 1024)).toString();
    check(prompt.trim(), "ACP task prompt is empty");
    const cancel = new AbortController(),
      interrupt = () => cancel.abort();
    process.once("SIGINT", interrupt);
    process.once("SIGTERM", interrupt);
    try {
      const result = await acpTask({
        peer: target,
        cwd: string(values.cwd),
        prompt,
        sessionId: values.session,
        provider: values.provider,
        expectedRevision: values["expected-revision"],
        allowCommands: values["allow-command"] || [],
        signal: cancel.signal,
        event: (message) => writeWire(process.stderr, message),
      });
      writeWire(process.stdout, result);
    } finally {
      process.removeListener("SIGINT", interrupt);
      process.removeListener("SIGTERM", interrupt);
    }
    return;
  }
  check(action === "proxy", "unknown ACP action");
  const client = await connectPeer(target, (message) => writeWire(process.stdout, message));
  const write = (async () => {
    for await (const line of lines(Bun.stdin.stream(), ACP_MESSAGE_LIMIT))
      client.send(acpMessage(parse(line)));
  })();
  try {
    await Promise.race([client.closed, write]);
  } finally {
    client.close();
  }
}
