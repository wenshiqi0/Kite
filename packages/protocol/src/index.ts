import rawDefaults from "kite/kite.defaults.json";

/** JSON enters packages as unknown and is checked before use. */
export type Json = null | boolean | number | string | Json[] | { [key: string]: Json | undefined };
export type ObjectValue = { [key: string]: Json | undefined };
export function object(value: unknown): ObjectValue {
  if (value === null || typeof value !== "object" || Array.isArray(value))
    throw new Error("object required");
  return value as ObjectValue;
}
export function array(value: unknown): Json[] {
  if (!Array.isArray(value)) throw new Error("array required");
  return value as Json[];
}
export function string(value: unknown): string {
  if (typeof value !== "string") throw new Error("string required");
  return value;
}
export function integer(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value))
    throw new Error("safe integer required");
  return value;
}
export function parse(text: string): Json {
  return JSON.parse(text) as Json;
}
export function json(value: unknown): Json {
  return parse(JSON.stringify(value));
}
export function optionalString(value: unknown): string {
  return typeof value === "string" ? value : "";
}
export function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}
export const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
export const SESSION_ID = /^[a-f0-9]{32,64}$/;
export const MAX_FILE = 25 * 1024 * 1024;
export const RPC_LIMIT = 40 * 1024 * 1024;
const MANAGED_PROVIDERS = ["dsh", "ply", "antigravity", "pi"] as const;
export type ManagedProvider = (typeof MANAGED_PROVIDERS)[number];
export const PROVIDERS = ["codex", "claude", ...MANAGED_PROVIDERS] as const;
export type Provider = (typeof PROVIDERS)[number];
export const CHAT_PROVIDERS = ["codex", ...MANAGED_PROVIDERS] as const;
export type ChatProvider = (typeof CHAT_PROVIDERS)[number];

export function isManagedProvider(value: unknown): value is ManagedProvider {
  return MANAGED_PROVIDERS.some((provider) => provider === value);
}

export function isChatProvider(value: unknown): value is ChatProvider {
  return value === "codex" || isManagedProvider(value);
}
export interface Reference {
  source: string;
  agent: string;
  kind: string;
  value: string;
}
export const DELEGATION_POLICIES = [
  "strict",
  "human_in_the_loop",
  "isolated_auto",
  "auto",
] as const;
export type DelegationPolicy = (typeof DELEGATION_POLICIES)[number];
export const REMOTE_SESSION_STATES = [
  "idle",
  "working",
  "waiting_approval",
  "waiting_question",
  "failed",
  "released",
] as const;
export type RemoteSessionState = (typeof REMOTE_SESSION_STATES)[number];
export interface SessionParent {
  machine: string;
  sessionId: string;
  provider?: string;
}
export interface SessionDelegation {
  parent?: SessionParent;
  spawnedBy?: SessionParent;
  label?: string;
  role?: string;
  policy: DelegationPolicy;
  writeLock?: boolean;
  worktreeIsolated?: boolean;
  inheritedFromParent?: boolean;
}
export interface SessionHandoffOrigin {
  from_host_id?: string;
  from_machine?: string;
  from_session_id: string;
  from_provider: string;
  from_title?: string;
  handed_off_at_ms: number;
}
export interface SessionSelection {
  model?: string;
  effort?: string;
  serviceTier?: string;
}
export function boundedString(value: unknown, limit: number): string {
  const text = string(value);
  const chars = [...text];
  check(
    text.trim() &&
      chars.length <= limit &&
      chars.every((ch) => ch.charCodeAt(0) >= 32 && ch.charCodeAt(0) !== 127),
    "invalid bounded string",
  );
  return text;
}
export function delegationPolicy(value: unknown): DelegationPolicy {
  const policy = DELEGATION_POLICIES.find((entry) => entry === value);
  check(policy, "invalid delegation policy");
  return policy;
}
export function remoteSessionState(value: unknown): RemoteSessionState {
  const state = REMOTE_SESSION_STATES.find((entry) => entry === value);
  check(state, "invalid remote session state");
  return state;
}
export function boolean(value: unknown): boolean {
  check(typeof value === "boolean", "boolean required");
  return value;
}
export type StandaloneDefaults = {
  provider?: ChatProvider;
  model?: string;
  effort?: string;
  policy?: "strict" | "human_in_the_loop" | "auto";
};

export function standaloneDefaults(value: unknown): StandaloneDefaults {
  const row = object(value);
  check(
    Object.keys(row).every((key) => ["provider", "model", "effort", "policy"].includes(key)),
    "unknown standalone default",
  );
  const { provider, model, effort, policy } = row;
  check(provider === undefined || isChatProvider(provider), "invalid standalone provider");
  check(provider || (model === undefined && effort === undefined), "select a provider first");
  check(
    policy === undefined ||
      policy === "strict" ||
      policy === "human_in_the_loop" ||
      policy === "auto",
    "invalid standalone permission",
  );
  return {
    ...(provider && { provider }),
    ...(model !== undefined && { model: boundedString(model, 256).trim() }),
    ...(effort !== undefined && { effort: boundedString(effort, 64).trim() }),
    ...(policy && { policy }),
  };
}

export function sessionParent(value: unknown): SessionParent {
  const row = object(value);
  return {
    machine: boundedString(row.machine, 128),
    sessionId: boundedString(row.sessionId, 128),
    ...(row.provider === undefined ? {} : { provider: boundedString(row.provider, 64) }),
  };
}
export function sessionDelegation(value: unknown): SessionDelegation {
  const row = object(value);
  const parent = row.parent === undefined ? undefined : sessionParent(row.parent);
  const spawnedBy = row.spawnedBy === undefined ? undefined : sessionParent(row.spawnedBy);
  check(!(parent && spawnedBy), "delegation parent and spawnedBy are mutually exclusive");
  return {
    policy: delegationPolicy(row.policy),
    ...(parent === undefined ? {} : { parent }),
    ...(spawnedBy === undefined ? {} : { spawnedBy }),
    ...(row.label === undefined ? {} : { label: boundedString(row.label, 120) }),
    ...(row.role === undefined ? {} : { role: boundedString(row.role, 64) }),
    ...(row.writeLock === undefined ? {} : { writeLock: boolean(row.writeLock) }),
    ...(row.worktreeIsolated === undefined
      ? {}
      : { worktreeIsolated: boolean(row.worktreeIsolated) }),
    ...(row.inheritedFromParent === undefined
      ? {}
      : { inheritedFromParent: boolean(row.inheritedFromParent) }),
  };
}
export function sessionHandoffOrigin(value: unknown): SessionHandoffOrigin {
  const row = object(value);
  const handedOffAt = integer(row.handed_off_at_ms);
  check(handedOffAt >= 0, "invalid handoff timestamp");
  const fromHostId =
    row.from_host_id === undefined || row.from_host_id === null || row.from_host_id === ""
      ? undefined
      : boundedString(row.from_host_id, 128);
  const fromMachine =
    row.from_machine === undefined || row.from_machine === null || row.from_machine === ""
      ? undefined
      : boundedString(row.from_machine, 128);
  const fromTitle =
    row.from_title === undefined || row.from_title === null || row.from_title === ""
      ? undefined
      : boundedString(row.from_title, 512);
  return {
    ...(fromHostId === undefined ? {} : { from_host_id: fromHostId }),
    ...(fromMachine === undefined ? {} : { from_machine: fromMachine }),
    from_session_id: boundedString(row.from_session_id, 128),
    from_provider: boundedString(row.from_provider, 64),
    ...(fromTitle === undefined ? {} : { from_title: fromTitle }),
    handed_off_at_ms: handedOffAt,
  };
}
export function sessionSelection(value: unknown): SessionSelection {
  const row = object(value);
  return {
    ...(row.model === undefined ? {} : { model: boundedString(row.model, 256) }),
    ...(row.effort === undefined ? {} : { effort: boundedString(row.effort, 64) }),
    ...(row.serviceTier === undefined ? {} : { serviceTier: boundedString(row.serviceTier, 64) }),
  };
}
export interface SessionRecord {
  id: string;
  provider: Provider;
  title: string;
  cwd?: string | null;
  reference?: Reference | null;
  terminal_id?: string | null;
  pane_id?: string | null;
  workspace_id?: string | null;
  agent_name?: string | null;
  archived?: boolean;
  delegation?: SessionDelegation;
  acp_selection?: SessionSelection;
  handoff?: SessionHandoffOrigin;
  [key: string]: unknown;
}
export interface Catalog {
  version: 1;
  revision: number;
  sessions: SessionRecord[];
  now_ms?: number;
}
export function reference(value: unknown): Reference {
  const r = object(value);
  const agent = string(r.agent);
  const kind = string(r.kind);
  let source = string(r.source);
  if (
    kind === "id" &&
    (agent === "codex" || agent === "claude") &&
    (source === `herdr:${agent}` || source === `hc:${agent}`)
  ) {
    source = `kite:${agent}`;
  }
  return { source, agent, kind, value: string(r.value) };
}
export function session(value: unknown): SessionRecord {
  const row = object(value),
    id = string(row.id),
    provider = string(row.provider),
    title = string(row.title);
  check(SESSION_ID.test(id), "invalid session ID");
  check(provider === "claude" || isChatProvider(provider), "invalid provider");
  const result: SessionRecord = { ...row, id, provider, title };
  if (row.cwd !== undefined) result.cwd = row.cwd === null ? null : string(row.cwd);
  for (const key of ["terminal_id", "pane_id", "workspace_id", "agent_name"] as const) {
    const value = row[key];
    result[key] = value === undefined || value === null ? "" : string(value);
  }
  if (row.reference !== undefined) {
    result.reference = row.reference === null ? null : reference(row.reference);
    if (result.reference)
      check(result.reference.agent === provider, "session reference provider mismatch");
  }
  if (row.archived !== undefined) {
    check(typeof row.archived === "boolean", "invalid archive state");
    result.archived = row.archived;
  }
  if (row.delegation !== undefined) result.delegation = sessionDelegation(row.delegation);
  if (row.acp_selection !== undefined) result.acp_selection = sessionSelection(row.acp_selection);
  if (row.handoff !== undefined && row.handoff !== null) {
    result.handoff = sessionHandoffOrigin(row.handoff);
  } else {
    delete result.handoff;
  }
  return result;
}
export function catalogEnvelope(value: unknown) {
  const row = object(value);
  check(row.version === 1, "unsupported session catalog");
  check(integer(row.revision) >= 0, "invalid catalog revision");
  const rows = array(row.sessions);
  check(rows.length <= 1024, "session capacity exceeded");
  return { version: 1 as const, revision: integer(row.revision), sessions: rows };
}
export function catalog(value: unknown): Catalog {
  const envelope = catalogEnvelope(value);
  return { ...envelope, sessions: envelope.sessions.map(session) };
}
export interface Model {
  model: string;
  displayName: string;
  description: string;
  hidden: boolean;
  isDefault: boolean;
  inputModalities: string[];
  supportedReasoningEfforts: { reasoningEffort: string; description: string }[];
  defaultReasoningEffort: string;
}
export function models(value: unknown): Model[] {
  const rows = array(value);
  check(rows.length > 0 && rows.length <= 512, "invalid model catalog");
  return rows.map((value) => {
    const r = object(value);
    return {
      model: string(r.model),
      displayName: string(r.displayName),
      description: optionalString(r.description),
      hidden: r.hidden === true,
      isDefault: r.isDefault === true,
      inputModalities: array(r.inputModalities).map(string),
      defaultReasoningEffort: string(r.defaultReasoningEffort),
      supportedReasoningEfforts: array(r.supportedReasoningEfforts).map((e) => {
        const entry = object(e);
        return {
          reasoningEffort: string(entry.reasoningEffort),
          description: optionalString(entry.description),
        };
      }),
    };
  });
}
export type NativeBlock =
  | { type: "text"; text: string }
  | { type: "image"; mimeType: string; data: string }
  | { type: "skill"; name: string; path: string };
export interface RpcMessage {
  jsonrpc?: string;
  id?: string | number | null;
  method?: string;
  params?: Json;
  result?: Json;
  error?: { code: number; message: string };
}
export interface NativeAdapter {
  models: Model[];
  currentModel: string;
  currentEffort: string;
  settings?: SessionSetting[];
  configure?(values: Record<string, string>): Promise<void>;
  account?(): Promise<ObjectValue>;
  rateLimits?(): Promise<ObjectValue>;
  skills?(cwds: string[]): Promise<ObjectValue>;
  alive(): boolean;
  prepare(): void;
  run(blocks: NativeBlock[], model: string, effort: string): Promise<string | undefined>;
  steer(blocks: NativeBlock[]): Promise<boolean>;
  cancel(): void;
  approve(request: ObjectValue, accepted: boolean): Promise<void>;
  close(): void;
}
export interface SessionSetting {
  id: string;
  name: string;
  currentValue: string;
  options: { value: string; name: string }[];
}
export interface NativeOptions {
  command: string[];
  cwd: string;
  sessionId?: string;
  model: string;
  route: string;
  stateDir?: string;
  saved?: Json;
  inspect?: boolean;
  event: (event: ObjectValue) => void;
  permission: (request: ObjectValue) => void;
  persist: (value: Json) => void;
  onDeliver?: () => void;
}

export function rpcMessage(value: unknown): RpcMessage {
  const row = object(value),
    message: RpcMessage = {};
  if (row.id !== undefined) {
    check(
      row.id === null || typeof row.id === "string" || typeof row.id === "number",
      "invalid RPC ID",
    );
    message.id = row.id;
  }
  if (row.jsonrpc !== undefined) message.jsonrpc = string(row.jsonrpc);
  if (row.method !== undefined) message.method = string(row.method);
  if (row.params !== undefined) message.params = row.params;
  if (row.result !== undefined) message.result = row.result;
  if (row.error !== undefined) {
    const error = object(row.error);
    message.error = { code: integer(error.code), message: string(error.message) };
  }
  return message;
}

export interface ProviderModelDefault {
  model: string;
  effort?: string;
}

export interface SubtaskDefault extends ProviderModelDefault {
  provider: ChatProvider;
}

export interface RuntimeDefaults {
  subtask: SubtaskDefault;
  providers: Partial<Record<ChatProvider, ProviderModelDefault>>;
}

function providerModelDefault(value: unknown): ProviderModelDefault {
  const row = object(value);
  check(
    Object.keys(row).every((key) => key === "model" || key === "effort"),
    "unknown provider default field",
  );
  return {
    model: boundedString(row.model, 256),
    ...(row.effort === undefined ? {} : { effort: boundedString(row.effort, 64) }),
  };
}

export function runtimeDefaults(value: unknown): RuntimeDefaults {
  const root = object(value);
  check(
    Object.keys(root).every((key) => key === "subtask" || key === "providers"),
    "unknown runtime defaults section",
  );
  const subtaskRow = object(root.subtask);
  check(
    Object.keys(subtaskRow).every(
      (key) => key === "provider" || key === "model" || key === "effort",
    ),
    "unknown subtask default field",
  );
  const subtaskProvider = subtaskRow.provider;
  check(isChatProvider(subtaskProvider), "invalid subtask default provider");
  const subtask: SubtaskDefault = {
    provider: subtaskProvider,
    model: boundedString(subtaskRow.model, 256),
    ...(subtaskRow.effort === undefined ? {} : { effort: boundedString(subtaskRow.effort, 64) }),
  };
  const providersRow = root.providers === undefined ? {} : object(root.providers);
  const providers: Partial<Record<ChatProvider, ProviderModelDefault>> = {};
  for (const [provider, entry] of Object.entries(providersRow)) {
    check(isChatProvider(provider), "invalid runtime default provider");
    providers[provider] = providerModelDefault(entry);
  }
  return { subtask, providers };
}

export const RUNTIME_DEFAULTS: RuntimeDefaults = runtimeDefaults(rawDefaults);

export function preferredProviderSelection(
  provider: string,
  isSubtask = false,
  defaults: RuntimeDefaults = RUNTIME_DEFAULTS,
): ProviderModelDefault | undefined {
  if (isSubtask && provider === defaults.subtask.provider) {
    return {
      model: defaults.subtask.model,
      ...(defaults.subtask.effort === undefined ? {} : { effort: defaults.subtask.effort }),
    };
  }
  return isChatProvider(provider) ? defaults.providers[provider] : undefined;
}
