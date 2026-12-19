import { existsSync, realpathSync, statSync } from "node:fs";
import { isAbsolute, relative } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  array,
  check,
  isChatProvider,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  type ProviderModelDefault,
  preferredProviderSelection,
  type RpcMessage,
  type SessionRecord,
  type SessionSelection,
  string,
} from "@kite/protocol";
import { home, run, selfCommand } from "@kite/runtime";
import { type RpcClient, RpcProcess } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { observeCodexProxyLine, readRegistry, sessionOpen } from "./codex";
import { websocketRpc } from "./websocket";

export interface AcpBackend {
  thread: string;
  model: string;
  effort: string;
  serviceTier?: string;
  models?: ObjectValue[];
  settings?: ObjectValue[];
  status?: string;
  call(method: string, params: Json): Promise<Json>;
  write(message: RpcMessage): void;
  close(): void;
}

export function within(root: string, path: string): boolean {
  const child = relative(root, path);
  return child !== ".." && !child.startsWith("../") && !isAbsolute(child);
}

export interface CwdStatus {
  cwd: string;
  cwdExists: boolean;
  inWorkspace: boolean;
  lexicalInWorkspace: boolean;
}

export class WorkspacePaths {
  private roots: string[];
  constructor(workspaces: string[]) {
    check(
      workspaces.length > 0 && workspaces.length <= 32,
      "ACP requires explicit workspace roots",
    );
    this.roots = workspaces.map((path) => realpathSync(path));
  }
  configuredRoots(): readonly string[] {
    return [...this.roots];
  }
  private resolve(path: string): string {
    check(isAbsolute(path) && !path.split("/").includes(".."), "invalid absolute ACP path");
    let actual: string;
    try {
      actual = realpathSync(path);
    } catch {
      throw new Error("ACP path unavailable (path does not exist or is inaccessible)");
    }
    check(
      this.roots.some((root) => within(root, actual)),
      `ACP path is outside configured workspaces (allowed roots: ${this.roots.join(", ")})`,
    );
    return actual;
  }
  cwd(path: string): string {
    const actual = this.resolve(path);
    check(statSync(actual).isDirectory(), "ACP working directory must be a directory");
    return actual;
  }
  inspectCwd(path: string | null | undefined): CwdStatus {
    if (!path || !isAbsolute(path) || path.split("/").includes("..")) {
      return { cwd: path ?? "", cwdExists: false, inWorkspace: false, lexicalInWorkspace: false };
    }
    const lexicalInWorkspace = this.roots.some((root) => within(root, path));
    try {
      const actual = realpathSync(path);
      if (!statSync(actual).isDirectory()) {
        return { cwd: path, cwdExists: false, inWorkspace: false, lexicalInWorkspace };
      }
      return {
        cwd: actual,
        cwdExists: true,
        inWorkspace: this.roots.some((root) => within(root, actual)),
        lexicalInWorkspace,
      };
    } catch {
      return { cwd: path, cwdExists: false, inWorkspace: false, lexicalInWorkspace };
    }
  }
  prompt(value: unknown): ObjectValue[] {
    const blocks = array(value).map(object);
    check(blocks.length > 0 && blocks.length <= 64, "unsupported ACP prompt content");
    return blocks.map((block) => {
      if (block.type === "text") return { type: "text", text: string(block.text) };
      check(block.type === "resource_link", "unsupported ACP prompt content");
      const uri = string(block.uri);
      check(!decodeURIComponent(uri).split("/").includes(".."), "invalid ACP attachment path");
      const path = isAbsolute(uri) ? uri : fileURLToPath(uri);
      const actual = this.resolve(path);
      check(statSync(actual).isFile(), "ACP attachment must be a regular file");
      return { type: "text", text: pathToFileURL(actual).href };
    });
  }
}

export async function verifyRevision(cwd: string, value: unknown): Promise<void> {
  if (value === undefined) return;
  const expected = string(value);
  check(/^[a-f0-9]{40}$/.test(expected), "invalid expected source revision");
  const { stdout, code } = await run(["git", "-C", cwd, "rev-parse", "HEAD"], { timeout: 5000 });
  check(
    code === 0 && stdout.toString().trim() === expected,
    "remote workspace source revision differs from the requested build",
  );
  const dirty = await run(
    [
      "git",
      "-C",
      cwd,
      "-c",
      "core.fsmonitor=false",
      "status",
      "--porcelain",
      "--untracked-files=normal",
    ],
    {
      timeout: 5000,
    },
  );
  check(dirty.code === 0 && !dirty.stdout.length, "remote build workspace is not clean");
}

export function applyPreferredBackendDefault(
  models: ObjectValue[] | undefined,
  fallbackModel: string,
  fallbackEffort: string,
  preferred: ProviderModelDefault | undefined,
): { model: string; effort: string } {
  if (!preferred || !models) return { model: fallbackModel, effort: fallbackEffort };
  const spec = models.find((row) => row.model === preferred.model);
  if (!spec) return { model: fallbackModel, effort: fallbackEffort };
  const advertised = Array.isArray(spec.supportedReasoningEfforts)
    ? spec.supportedReasoningEfforts.map((entry) => object(entry).reasoningEffort)
    : undefined;
  const effort =
    (preferred.effort && (!advertised || advertised.includes(preferred.effort))
      ? preferred.effort
      : undefined) ??
    (spec.model === fallbackModel && (!advertised || advertised.includes(fallbackEffort))
      ? fallbackEffort
      : optionalString(spec.defaultReasoningEffort));
  return { model: preferred.model, effort };
}

function resolveVariantSelection(
  models: ObjectValue[] | undefined,
  selection: SessionSelection,
): SessionSelection {
  if (!selection.model || !models) return selection;
  if (models.some((row) => row.model === selection.model)) return selection;
  const candidates = [...models]
    .filter((row) => typeof row.model === "string" && row.model.length > 0)
    .sort((a, b) => string(b.model).length - string(a.model).length);
  for (const row of candidates) {
    const baseModel = string(row.model);
    const prefix = `${baseModel}-`;
    if (!selection.model.startsWith(prefix)) continue;
    const variantEffort = selection.model.slice(prefix.length);
    const advertised = Array.isArray(row.supportedReasoningEfforts)
      ? row.supportedReasoningEfforts.map((entry) => object(entry).reasoningEffort)
      : [];
    if (!advertised.includes(variantEffort)) continue;
    check(
      selection.effort === undefined || selection.effort === variantEffort,
      "reasoning effort conflicts with model variant",
    );
    return { ...selection, model: baseModel, effort: variantEffort };
  }
  return selection;
}

export function selectModel(
  backend: AcpBackend,
  defaults: SessionSelection,
  requested: SessionSelection,
  codex: boolean,
  preferred?: ProviderModelDefault,
) {
  const base = applyPreferredBackendDefault(
    backend.models,
    backend.model,
    backend.effort,
    preferred,
  );
  const resolvedDefaults = resolveVariantSelection(backend.models, defaults);
  const resolvedRequested = resolveVariantSelection(backend.models, requested);
  const model = resolvedRequested.model ?? resolvedDefaults.model ?? base.model;
  const spec = backend.models?.find((row) => row.model === model);
  check(spec || (!backend.models && model === base.model), "model unavailable");
  const advertised = Array.isArray(spec?.supportedReasoningEfforts)
    ? spec.supportedReasoningEfforts.map((entry) => object(entry).reasoningEffort)
    : undefined;
  const effort =
    resolvedRequested.effort ??
    (model === (resolvedDefaults.model ?? base.model) ? resolvedDefaults.effort : undefined) ??
    (model === base.model && (!advertised || advertised.includes(base.effort))
      ? base.effort
      : optionalString(spec?.defaultReasoningEffort));
  if (advertised)
    check(
      advertised.includes(effort) || (!advertised.length && !effort),
      "reasoning effort unavailable",
    );
  else check(effort === base.effort, "reasoning effort unavailable");
  const tiers = Array.isArray(spec?.serviceTiers)
    ? spec.serviceTiers.map((entry) => object(entry).id)
    : [];
  const configuredTier = backend.serviceTier;
  const chosen =
    resolvedRequested.serviceTier ??
    (model === (resolvedDefaults.model ?? base.model) ? resolvedDefaults.serviceTier : undefined) ??
    (codex &&
    model === backend.model &&
    (configuredTier === "default" || tiers.includes(configuredTier))
      ? configuredTier
      : undefined);
  if (chosen === undefined) return { model, effort };
  const serviceTier = chosen === "fast" && tiers.includes("priority") ? "priority" : chosen;
  check(
    codex && (serviceTier === "default" || tiers.includes(serviceTier)),
    "model service tier unavailable",
  );
  return { model, effort, serviceTier };
}

async function listAllModels(rpc: RpcClient): Promise<ObjectValue[]> {
  const models: ObjectValue[] = [];
  let cursor: string | undefined;
  do {
    const page = object(await rpc.call("model/list", { limit: 100, includeHidden: false, cursor }));
    const next = optionalString(page.nextCursor) || undefined;
    const rows = array(page.data).map(object);
    check(
      models.length + rows.length <= 512 && (!next || (rows.length && next !== cursor)),
      "invalid owner model pagination",
    );
    models.push(...rows);
    cursor = next;
  } while (cursor);
  return models;
}

export async function connectBackend(
  record: SessionRecord,
  terminalPath: string,
  event: (message: RpcMessage) => void,
  request: (message: RpcMessage) => void,
): Promise<AcpBackend> {
  const agent = object(object(await sessionOpen(record.id, terminalPath, false)).agent),
    reference = object(agent.agent_session),
    thread = string(reference.value),
    pane = string(agent.pane_id);
  check(
    reference.kind === "id" &&
      reference.agent === record.provider &&
      isChatProvider(reference.agent),
    "structured owner identity unavailable",
  );
  let emitClose = false;
  const notifyClosed = () => {
    if (emitClose) event({ method: "_kite/backend_closed", params: { threadId: thread } });
  };
  let rpc: RpcClient;
  let processRpc: RpcProcess | undefined;
  if (record.provider === "codex" && !pane.startsWith("kite-harness-")) {
    // Connect directly to the Codex app-server Unix WebSocket in-process instead of
    // spawning a per-session Bun proxy child process.
    rpc = websocketRpc(readRegistry(pane).socket, {
      notification: event,
      request,
      onClose: notifyClosed,
      onWrite: (line) => observeCodexProxyLine(pane, line),
    });
  } else {
    processRpc = new RpcProcess(
      selfCommand("proxy", "--pane", pane),
      record.cwd || home(),
      event,
      request,
    );
    rpc = processRpc;
  }
  try {
    await rpc.call("initialize", {
      clientInfo: { name: "kite-acp", version: "1" },
      capabilities: { experimentalApi: true },
    });
    rpc.write({ method: "initialized" });
    const [models, configResp, codexReadResp] = await Promise.all([
      listAllModels(rpc),
      rpc.call("config/read", {}),
      record.provider === "codex"
        ? rpc.call("thread/read", { threadId: thread, includeTurns: false })
        : Promise.resolve(undefined),
    ]);
    const config = optionalObject(object(configResp).config),
      fallbackModel =
        models.find((m) => m.model === config.model) ??
        models.find((m) => m.isDefault === true) ??
        models[0];
    check(fallbackModel, "owner model unavailable");
    const initialSelection = applyPreferredBackendDefault(
      models,
      string(fallbackModel.model),
      optionalString(config.model_reasoning_effort) ||
        optionalString(fallbackModel.defaultReasoningEffort),
      preferredProviderSelection(record.provider, record.delegation !== undefined),
    );
    const backend: AcpBackend = {
      thread,
      model: initialSelection.model,
      effort: initialSelection.effort,
      models,
      ...(typeof config.service_tier === "string" ? { serviceTier: config.service_tier } : {}),
      ...(Array.isArray(config.session_settings)
        ? { settings: config.session_settings.map(object) }
        : {}),
      call: (method, params) => rpc.call(method, params),
      write: (message) => rpc.write(message),
      close: () => rpc.close(),
    };
    if (record.provider === "codex") {
      const loaded = object(object(codexReadResp).thread);
      check(loaded.id === thread, "loaded owner identity mismatch");
      const path = loaded.path;
      if (path === null || (typeof path === "string" && isAbsolute(path) && !existsSync(path))) {
        // Naming persists the empty rollout so resume can subscribe before the first turn.
        await backend.call("thread/name/set", { threadId: thread, name: record.title || "Kite" });
      }
    }
    const resumed = object(
      object(await backend.call("thread/resume", { threadId: thread, excludeTurns: true })).thread,
    );
    check(resumed.id === thread, "resumed owner identity mismatch");
    backend.status = optionalString(optionalObject(resumed.status).type) || "unknown";
    check(rpc.alive(), "native runtime disconnected");
    emitClose = true;
    if (processRpc) void processRpc.child.exited.then(notifyClosed);
    return backend;
  } catch (error) {
    rpc.close();
    throw error;
  }
}
