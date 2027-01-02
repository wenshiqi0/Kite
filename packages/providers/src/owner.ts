import {
  appendFileSync,
  chmodSync,
  closeSync,
  existsSync,
  fstatSync,
  fsyncSync,
  ftruncateSync,
  lstatSync,
  openSync,
  realpathSync,
  rmSync,
  statSync,
} from "node:fs";
import { createServer, type Socket } from "node:net";
import { join, resolve } from "node:path";
import { Readable } from "node:stream";
import { currentScopeOomBaseline, readScopeOomKills, type ScopeOomBaseline } from "@kite/platform";
import {
  array,
  check,
  delegationPolicy,
  type Json,
  json,
  MAX_FILE,
  type Model,
  type NativeAdapter,
  type NativeBlock,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RPC_LIMIT,
  type SessionSetting,
  standaloneDefaults,
  string,
} from "@kite/protocol";
import { atomic, lines, locked, readJson, same, sha256, startTicks } from "@kite/runtime";
import { RpcError, RpcTimeoutError, TurnCancelled } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { tailText } from "./acp-state";
import {
  ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
  type AntigravityCatalogSnapshot,
  antigravitySettingsFromCache,
  clearAntigravityCatalogCache,
  isHarnessStateDirManaged,
  readAntigravityCatalogCache,
} from "./antigravity-catalog";
import {
  acceptSessionTitle,
  assertAutoDelegationAuthorized,
  cleanProvisionalTitle,
  noteSession,
  reconcileStandaloneDelegationOnHumanTurn,
} from "./catalog";
import {
  connectHarness,
  type HarnessInfo,
  harnessDirectory,
  harnessInfo,
  migrationContext,
} from "./harness";
import {
  capturePinnedCwdIdentity,
  formatChildOomNotice,
  formatFailedChildOomError,
  formatRecoveryContextBlock,
  hasCompletedProtocol2History,
  hasMalformedPinnedCwdFields,
  hasMissingNativeContext,
  INTERRUPTED_ERROR_DEFAULT,
  isLegacyPreProtocol2State,
  isValidProtocol2State,
  type PinnedCwdIdentity,
  type RecoveryContext,
  sanitizeErrorObject,
  sanitizePinnedCwdIdentity,
  sanitizeRecoveryContext,
  verifyPinnedCwdIdentity,
} from "./harness-recovery";
import {
  clearCallerBinding,
  createInitialTodoSessionState,
  renderTodoContext,
  renderTodoRefreshBlock,
  sanitizeTodoSessionContextState,
  type TodoSessionContextState,
} from "./kite-context";
import { contentFingerprint, projectContent, storeToolText } from "./media";
import { waitForAdapterExit } from "./native";
import { AntigravityUpstreamError, readAntigravityUsage } from "./native/antigravity";
import { approvalFields, permissionValues } from "./permissions";
import { maybeGenerateFallbackTitle } from "./session-title";
import {
  extractOutputAnchor,
  INLINE_TOOL_BYTES,
  normalizeAcpLocations,
  previewArguments,
  toolItemType,
  truncateUtf8,
} from "./tool-preview";
import { nativeInput } from "./uploads";

// Preserve live deltas immediately. Older clients also poll history, so a
// long-running message needs durable, bounded progress before its final row.
const CHECKPOINT_MS = 500;
const CHECKPOINT_BYTES = 64 * 1024;
const STREAM_RESUME_MAX_BYTES = 512 * 1024;
const LIVE_ITEM_MAX_BYTES = 512 * 1024;
const MAX_INFLIGHT_PER_SOCKET = 32;
const MAX_CONTROL_READ_INFLIGHT_PER_SOCKET = 16;
const MAX_PRIORITY_INFLIGHT_PER_SOCKET = 16;
const DEFER_ACTIVE_CONNECT = Symbol("defer_active_connect");
const SAFE_INVALID_PARAMS_MESSAGES = new Set([
  "harness thread mismatch",
  "turn expired",
  "turn interrupted",
  "remote session already has an active turn",
  "model unavailable",
  "reasoning effort unavailable",
  "permission choice unavailable",
  "invalid skill working directories",
  "pending input limit reached",
  "pending input exceeds limit",
  "approval expired",
  "invalid approval decision",
  "permission expired",
  "permission session mismatch",
  "permission option unavailable",
]);
const SAFE_BACKEND_ERROR_MESSAGES = new Set([
  "native adapter unavailable",
  "native turn disconnected",
  "native runtime disconnected",
  "native runtime is closed",
  "native steering failed; delivery may have occurred",
  "saved native session context is missing",
  "pinned session working directory unavailable",
  "Antigravity quota read failed",
  "Antigravity quota read timed out",
  "invalid Antigravity quota response",
  "unexpected Antigravity quota command",
  "failed to persist standalone session policy",
  "remote session is archived",
  "strict delegated session cannot escalate to automatic permission policy",
  "a separate linked Git worktree is required",
  "provider has not enabled an isolated automatic permission mode",
  'session cannot escalate to "auto" policy from a non-automatic delegation',
]);
function normalizeCwd(cwd: string): string {
  try {
    return realpathSync(cwd);
  } catch {
    return resolve(cwd);
  }
}
type Stream = {
  id: string;
  content: Json[];
  blockCount: number;
  savedChars: number;
  unsavedBytes: number;
  revision: number;
  replaced?: boolean;
  capped?: boolean;
};
type Queued = [NativeBlock[], string, string, Record<string, string>];
type InputParams = { socket: Socket; value: Json };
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
const textBlockCount = (blocks: Json | NativeBlock[] | undefined): number =>
  Array.isArray(blocks) ? blocks.map(object).filter((b) => b.type === "text").length : 0;
const textContentJoined = (blocks: Json | NativeBlock[] | undefined): string =>
  typeof blocks === "string"
    ? blocks
    : Array.isArray(blocks)
      ? blocks
          .map(object)
          .filter((b) => b.type === "text")
          .map((b) => optionalString(b.text))
          .join("")
      : "";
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
  private dyingAdapters = new Set<NativeAdapter>();
  private readonly pinnedCwd: string;
  private readonly pinnedCwdMustExist: boolean;
  private readonly pinnedCwdDev: string | undefined;
  private readonly pinnedCwdIno: string | undefined;
  private readonly pinnedCwdBirthtimeNs: string | undefined;
  private readonly pinnedCwdInvalid: boolean;
  private warmCatalog: AntigravityCatalogSnapshot | undefined;
  private warmCatalogCwd: string | undefined;
  private connectPromise: Promise<void> | undefined;
  private initConnectPromise: Promise<void> | undefined;
  private lockedConnectPromise: Promise<void> | undefined;
  private shutdownPromise: Promise<void> | undefined;
  private connectGeneration = 0;
  private connectError: Error | undefined;
  private connectErrors = new WeakSet<Error>();
  private warmUsageRequest: Promise<ObjectValue> | undefined;
  private bootCancelResolvers = new Set<() => void>();
  private closeController = new AbortController();
  private pending = new Map<string, ObjectValue>();
  private queued: Queued[] = [];
  // The persisted queue contains only native inputs. Bind launch options to
  // the connection and the actual message, not the shared turn ID.
  private readonly queuedParams = new WeakMap<Queued, InputParams>();
  private activeParams: InputParams | undefined;
  private selection: [string, string, Record<string, string>] | undefined;
  private selectionNative: NativeAdapter | undefined;
  private activeSelection: [string, string, Record<string, string>] | undefined;
  private activeOnDeliver: (() => void) | undefined;
  private turn: string | undefined;
  private lastTurn: string | undefined;
  private lastStatus: "completed" | "failed" | "interrupted" | undefined;
  private lastError: ObjectValue | undefined;
  private recoveredInterruption = false;
  private pendingRecoveryContext: RecoveryContext | undefined;
  private todoContextState: TodoSessionContextState | undefined;
  private turnBaseline: ScopeOomBaseline | undefined;
  private readonly resourceDeps: Required<OwnerResourceDeps>;
  private preservedSettings: Record<string, string> | undefined;
  private revision = 0;
  private lastStateMetaJson = "";
  private nativeCreated = false;
  private nativeDelivered = false;
  private legacyMigrationPending = false;
  private legacyMigrationBytes: number | undefined;
  private cancelled = false;
  private cancelEpoch = 0;
  private appends = 0;
  private saved: Json | undefined;
  private migration: string | undefined;
  private stream: Stream | undefined;
  private lastTurnAssistantPreview = "";
  private catalogNoteTail: Promise<unknown> = Promise.resolve();
  private messageRevisions = new Map<string, number>();
  private emittedTexts = new Map<string, string>();
  private persistenceError: ObjectValue | undefined;
  private droppedRecord = false;
  private unpersistedRecords: Array<{
    id: string;
    type: string;
    payload: ObjectValue;
  }> = [];
  private startedMessages = new Set<string>();
  private toolMeta = new Map<string, { type: string; name: string }>();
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
    const savedObj =
      this.saved && typeof this.saved === "object" && !Array.isArray(this.saved)
        ? object(this.saved)
        : undefined;
    let previousState: ObjectValue | undefined;
    let stateFileExists = false;
    let stateFileInvalid = false;
    let hasProtocol2State = false;
    let previousLegacyMigrationPending = false;
    let previousLegacyMigrationBytes: number | undefined;
    let previousNativeCreated: boolean | undefined;
    let previousNativeDelivered: boolean | undefined;
    let previousPinnedCwd: PinnedCwdIdentity | undefined;
    const stateFile = join(path, "state.json");
    if (existsSync(stateFile)) {
      stateFileExists = true;
      try {
        const previous = object(readJson(stateFile));
        previousState = previous;
        hasProtocol2State = isValidProtocol2State(previous);
        previousPinnedCwd = sanitizePinnedCwdIdentity(previous);
        if (hasProtocol2State) {
          if (typeof previous.native_created === "boolean") {
            previousNativeCreated = previous.native_created;
          }
          if (typeof previous.native_delivered === "boolean") {
            previousNativeDelivered = previous.native_delivered;
          }
          if (previous.legacy_migration_pending === true) {
            previousLegacyMigrationPending = true;
            if (
              typeof previous.legacy_migration_bytes === "number" &&
              Number.isSafeInteger(previous.legacy_migration_bytes) &&
              previous.legacy_migration_bytes >= 0
            ) {
              previousLegacyMigrationBytes = previous.legacy_migration_bytes;
            }
          }
        } else if (previous.protocol === 2) {
          if (previous.native_created === true) previousNativeCreated = true;
          if (previous.native_delivered === true) previousNativeDelivered = true;
        }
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
        this.todoContextState = sanitizeTodoSessionContextState(previous.todo_context_state);
      } catch {
        stateFileInvalid = true;
      }
    }
    const capturedRawCwd = capturePinnedCwdIdentity(this.info.cwd);
    const hasMalformedPinned = hasMalformedPinnedCwdFields(previousState, previousPinnedCwd);
    const isUnrecognizedState =
      stateFileExists &&
      (stateFileInvalid || (!hasProtocol2State && !isLegacyPreProtocol2State(previousState)));
    const isStrippedNewFormatP2 =
      !previousPinnedCwd &&
      hasProtocol2State &&
      (previousState?.native_created !== undefined ||
        previousState?.native_delivered !== undefined ||
        previousState?.legacy_migration_pending !== undefined);
    this.pinnedCwdInvalid = hasMalformedPinned || isUnrecognizedState || isStrippedNewFormatP2;

    if (previousPinnedCwd) {
      this.pinnedCwd = previousPinnedCwd.cwd;
      this.pinnedCwdMustExist = true;
      if (previousPinnedCwd.dev !== undefined && previousPinnedCwd.ino !== undefined) {
        this.pinnedCwdDev = previousPinnedCwd.dev;
        this.pinnedCwdIno = previousPinnedCwd.ino;
      }
      if (previousPinnedCwd.birthtimeNs !== undefined) {
        this.pinnedCwdBirthtimeNs = previousPinnedCwd.birthtimeNs;
      }
      if (
        previousPinnedCwd.dev === undefined ||
        previousPinnedCwd.ino === undefined ||
        previousPinnedCwd.birthtimeNs === undefined
      ) {
        try {
          const st = lstatSync(previousPinnedCwd.cwd, { bigint: true });
          const matchesExistingDevIno =
            previousPinnedCwd.dev === undefined ||
            previousPinnedCwd.ino === undefined ||
            (st.dev.toString() === previousPinnedCwd.dev &&
              st.ino.toString() === previousPinnedCwd.ino);
          if (
            !st.isSymbolicLink() &&
            st.isDirectory() &&
            realpathSync(previousPinnedCwd.cwd) === previousPinnedCwd.cwd &&
            matchesExistingDevIno
          ) {
            if (this.pinnedCwdDev === undefined || this.pinnedCwdIno === undefined) {
              this.pinnedCwdDev = st.dev.toString();
              this.pinnedCwdIno = st.ino.toString();
            }
            if (
              this.pinnedCwdBirthtimeNs === undefined &&
              typeof st.birthtimeNs === "bigint" &&
              st.birthtimeNs > 0n
            ) {
              this.pinnedCwdBirthtimeNs = st.birthtimeNs.toString();
            }
          }
        } catch {
          /* assertPinnedCwdAvailable() will fail closed on initialize/connect */
        }
      }
    } else if (capturedRawCwd) {
      this.pinnedCwd = capturedRawCwd.cwd;
      this.pinnedCwdMustExist = true;
      this.pinnedCwdDev = capturedRawCwd.dev;
      this.pinnedCwdIno = capturedRawCwd.ino;
      this.pinnedCwdBirthtimeNs = capturedRawCwd.birthtimeNs;
    } else {
      this.pinnedCwd = resolve(this.info.cwd);
      this.pinnedCwdMustExist = false;
    }
    const historyFile = join(path, "history.jsonl");
    const hasHistoryFile = existsSync(historyFile);
    const missingNativeContext = hasMissingNativeContext(path, previousState);
    const completedProtocol2 = hasCompletedProtocol2History(path, previousState);
    const validLegacyState = isLegacyPreProtocol2State(previousState);
    const deliveredFromState =
      !previousLegacyMigrationPending &&
      (previousNativeDelivered === true ||
        completedProtocol2 ||
        missingNativeContext ||
        (previousNativeDelivered === undefined && savedObj?.hasHistory === true));
    this.nativeCreated =
      this.saved !== undefined ||
      previousNativeCreated === true ||
      deliveredFromState ||
      completedProtocol2 ||
      missingNativeContext;
    this.nativeDelivered = deliveredFromState;
    this.legacyMigrationPending =
      !this.nativeDelivered &&
      !missingNativeContext &&
      hasHistoryFile &&
      ((this.saved === undefined && !this.nativeCreated && validLegacyState) ||
        previousLegacyMigrationPending);
    if (this.legacyMigrationPending) {
      this.legacyMigrationBytes =
        previousLegacyMigrationBytes !== undefined
          ? previousLegacyMigrationBytes
          : statSync(historyFile).size;
      this.migration = migrationContext(path, this.legacyMigrationBytes);
      if (this.migration === undefined) {
        this.legacyMigrationPending = false;
        this.legacyMigrationBytes = undefined;
      }
    }
  }
  private serialize<T>(fn: () => Promise<T> | T): Promise<T> {
    const next = this.tail.then(fn);
    this.tail = next.catch(() => {});
    return next;
  }
  private assertPinnedCwdAvailable(): void {
    check(!this.pinnedCwdInvalid, "pinned session working directory unavailable");
    if (!this.pinnedCwdMustExist) return;
    verifyPinnedCwdIdentity(
      this.pinnedCwd,
      this.pinnedCwdDev,
      this.pinnedCwdIno,
      this.pinnedCwdBirthtimeNs,
    );
  }
  async initialize(): Promise<void> {
    check(
      !(this.nativeCreated && this.saved === undefined),
      "saved native session context is missing",
    );
    this.assertPinnedCwdAvailable();
    const canFastStart =
      this.info.provider === "antigravity" &&
      this.saved === undefined &&
      !this.nativeCreated &&
      isHarnessStateDirManaged(this.path) &&
      process.env.KITE_DISABLE_ANTIGRAVITY_FAST_START !== "1";
    const cached = canFastStart
      ? readAntigravityCatalogCache(
          this.info.command,
          process.env,
          ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
          this.pinnedCwd,
        )
      : null;
    if (cached) {
      this.warmCatalog = cached;
      this.warmCatalogCwd = this.pinnedCwd;
      this.state("idle");
      this.preservedSettings = undefined;
      this.startBackgroundConnect();
      return;
    }
    this.state("idle");
    const initConnect = this.connect();
    this.initConnectPromise = initConnect;
    try {
      await initConnect;
    } finally {
      if (this.initConnectPromise === initConnect) this.initConnectPromise = undefined;
    }
    this.preservedSettings = undefined;
    if (this.stateMetaJson() !== this.lastStateMetaJson) {
      this.state("idle");
    }
  }
  private restStatus(): string {
    return this.lastStatus === "failed"
      ? "failed"
      : this.lastStatus === "interrupted"
        ? "cancelled"
        : this.lastStatus === "completed"
          ? "done"
          : "idle";
  }
  private initFailureMessage(): string {
    return this.info.provider === "antigravity"
      ? "Antigravity failed to initialize; inspect login/network and retry"
      : "Harness failed to initialize; inspect login/network and retry";
  }
  private isNativeRestarting(): boolean {
    const candidate = this.native as { isRestarting?: () => boolean } | undefined;
    return Boolean(candidate?.isRestarting?.());
  }
  private stateMetaJson(sessionSettings = this.activeSettings()): string {
    return JSON.stringify({
      sessionSettings,
      nativeCreated: this.nativeCreated,
      nativeDelivered: this.nativeDelivered,
      legacyMigrationPending: this.legacyMigrationPending,
      legacyMigrationBytes: this.legacyMigrationBytes ?? null,
    });
  }
  private syncRestStateIfChanged(): void {
    if (!this.turn && this.stateMetaJson() !== this.lastStateMetaJson) {
      try {
        this.state(this.stateDirty ?? this.restStatus());
        this.stateDirty = undefined;
      } catch {
        /* retain stateDirty until disk recovers */
      }
    }
  }
  private startConnect(background: boolean): Promise<void> {
    if (this.connectPromise) return this.connectPromise;
    if (this.native?.alive()) return Promise.resolve();
    if (this.closeController.signal.aborted) {
      if (!background) this.connectError = new Error("harness owner closed");
      return Promise.resolve();
    }
    const dying = this.native;
    this.native = undefined;
    if (dying) {
      this.dyingAdapters.add(dying);
      try {
        dying.close();
      } catch {
        /* best-effort cleanup of replaced native adapter */
      }
    }
    this.connectGeneration++;
    this.connectError = undefined;
    const pending = (async () => {
      if (dying) {
        try {
          await waitForAdapterExit(dying);
        } finally {
          this.dyingAdapters.delete(dying);
        }
        check(!this.closeController.signal.aborted, "harness owner closed");
      }
      await this.connect();
    })()
      .then(async () => {
        if (this.closeController.signal.aborted) {
          const closed = this.native;
          this.native = undefined;
          if (closed) {
            closed.close();
            await waitForAdapterExit(closed);
          }
          this.connectError = new Error("harness owner closed");
          return;
        }
        this.warmCatalog = undefined;
        this.warmCatalogCwd = undefined;
        this.connectError = undefined;
        this.syncRestStateIfChanged();
      })
      .catch((error: unknown) => {
        const err = error instanceof Error ? error : new Error(String(error));
        if (this.native && !this.native.alive()) {
          const dead = this.native;
          this.native = undefined;
          try {
            dead.close();
          } catch {
            /* best-effort cleanup of dead adapter */
          }
        }
        if (this.closeController.signal.aborted) {
          this.connectError = err;
          return;
        }
        this.connectErrors.add(err);
        this.connectError = err;
        if (
          background &&
          this.info.provider === "antigravity" &&
          isHarnessStateDirManaged(this.path)
        ) {
          clearAntigravityCatalogCache(this.info.command);
        }
        this.warmCatalog = undefined;
        this.warmCatalogCwd = undefined;
        if (background && !this.turn) {
          this.notify("error", {
            willRetry: false,
            error: {
              message: this.initFailureMessage(),
            },
          });
        }
      })
      .finally(() => {
        if (this.connectPromise === pending) this.connectPromise = undefined;
      });
    this.connectPromise = pending;
    return pending;
  }
  private startBackgroundConnect(): void {
    void this.startConnect(true);
  }
  private async waitForPendingConnect(
    pending: Promise<void>,
    waitForCancel: boolean,
  ): Promise<"done" | "cancelled"> {
    if (!waitForCancel) {
      await pending;
      return "done";
    }
    if (this.cancelled) return "cancelled";
    let cancelResolver: (() => void) | undefined;
    const cancelled = new Promise<"cancelled">((resolve) => {
      cancelResolver = () => resolve("cancelled");
      this.bootCancelResolvers.add(cancelResolver);
    });
    try {
      const outcome = await Promise.race([pending.then(() => "done" as const), cancelled]);
      return outcome === "cancelled" || this.cancelled ? "cancelled" : "done";
    } finally {
      if (cancelResolver) this.bootCancelResolvers.delete(cancelResolver);
    }
  }
  private async ensureConnected(waitForCancel = false): Promise<void> {
    let attemptedReconnect = false;
    while (!this.native || !this.native.alive()) {
      if (waitForCancel && this.cancelled) throw new TurnCancelled();
      check(!this.closeController.signal.aborted, "harness owner closed");
      let pending = this.connectPromise;
      if (!pending) {
        check(!attemptedReconnect, "native adapter unavailable");
        attemptedReconnect = true;
        pending = this.startConnect(false);
      }
      const outcome = await this.waitForPendingConnect(pending, waitForCancel);
      if (outcome === "cancelled") throw new TurnCancelled();
      if (this.native?.alive()) return;
      if (this.connectError) throw this.connectError;
    }
  }
  private startLockedConnect(startGen: number): Promise<void> {
    if (this.connectPromise) return this.connectPromise;
    if (this.lockedConnectPromise) return this.lockedConnectPromise;
    if (this.native?.alive() || this.connectGeneration !== startGen || this.turn) {
      return Promise.resolve();
    }
    const waiter = locked(join(this.path, "owner.lock"), async () => {
      check(!this.closeController.signal.aborted, "harness owner closed");
      if (this.connectPromise) {
        await this.connectPromise;
        return;
      }
      if (this.native?.alive() || this.connectGeneration !== startGen || this.turn) return;
      await this.startConnect(false);
    }).finally(() => {
      if (this.lockedConnectPromise === waiter) this.lockedConnectPromise = undefined;
    });
    this.lockedConnectPromise = waiter;
    return waiter;
  }
  private async readCatalog(method: "model/list" | "config/read"): Promise<Json> {
    const startGen = this.connectGeneration;
    let waitedForConnect = false;
    while (true) {
      check(!this.closeController.signal.aborted, "harness owner closed");
      if (!this.native && !this.warmCatalog) {
        const pending =
          this.connectPromise ??
          this.lockedConnectPromise ??
          (!waitedForConnect && this.connectGeneration === startGen && !this.turn
            ? this.startLockedConnect(startGen)
            : undefined);
        if (pending) {
          waitedForConnect = true;
          await pending;
        }
      }
      const result = await this.serialize(async (): Promise<Json | typeof DEFER_ACTIVE_CONNECT> => {
        check(!this.closeController.signal.aborted, "harness owner closed");
        if (!this.native && !this.warmCatalog) {
          if (this.connectPromise || this.lockedConnectPromise) return DEFER_ACTIVE_CONNECT;
          if (waitedForConnect || this.connectGeneration !== startGen || this.turn) {
            if (this.connectError) throw this.connectError;
            check(false, "native adapter unavailable");
          }
          return DEFER_ACTIVE_CONNECT;
        }
        return method === "model/list"
          ? json({ data: this.effectiveModels, nextCursor: null })
          : json({
              config: {
                model: this.effectiveCurrentModel,
                model_reasoning_effort: this.effectiveCurrentEffort,
                session_settings: this.effectiveSettings,
              },
            });
      });
      if (result !== DEFER_ACTIVE_CONNECT) return result;
    }
  }
  private async initializeRequest(): Promise<Json> {
    const startGen = this.connectGeneration;
    let waitedForConnect = false;
    while (true) {
      check(!this.closeController.signal.aborted, "harness owner closed");
      if (
        (this.connectPromise && (this.warmCatalog || this.turn)) ||
        (this.turn && this.isNativeRestarting())
      ) {
        return { serverInfo: { name: "kite-harness", version: "2" } };
      }
      if (!this.native?.alive() && (this.connectPromise || this.lockedConnectPromise)) {
        waitedForConnect = true;
        await (this.connectPromise ?? this.lockedConnectPromise);
        continue;
      }
      const result = await locked(
        join(this.path, "owner.lock"),
        async (): Promise<Json | typeof DEFER_ACTIVE_CONNECT> => {
          check(!this.closeController.signal.aborted, "harness owner closed");
          if (!this.turn && (this.missingTerminal || this.queuedDirty || this.stateDirty)) {
            await this.serialize(() => {
              if (!this.turn) {
                try {
                  this.retryTerminal();
                } catch {
                  /* disk may still be full; turn/start will enforce persistence */
                }
              }
            });
          }
          check(!this.closeController.signal.aborted, "harness owner closed");
          if (
            (this.connectPromise && (this.warmCatalog || this.turn)) ||
            (this.turn && this.isNativeRestarting())
          ) {
            return { serverInfo: { name: "kite-harness", version: "2" } };
          }
          if (!this.native || !this.native.alive()) {
            check(!this.turn, "native turn disconnected");
            if (this.connectPromise) return DEFER_ACTIVE_CONNECT;
            if (waitedForConnect || this.connectGeneration !== startGen) {
              if (this.connectError) throw this.connectError;
              check(false, "native adapter unavailable");
            }
            waitedForConnect = true;
            await this.startConnect(false);
            check(!this.closeController.signal.aborted, "harness owner closed");
            if (this.native?.alive()) {
              return { serverInfo: { name: "kite-harness", version: "2" } };
            }
            if (this.connectError) throw this.connectError;
            check(false, "native adapter unavailable");
          }
          return { serverInfo: { name: "kite-harness", version: "2" } };
        },
      );
      if (result !== DEFER_ACTIVE_CONNECT) return result;
    }
  }
  private async submitTurn(
    method: "turn/start" | "turn/steer",
    p: ObjectValue,
    socket?: Socket,
  ): Promise<Json> {
    const params =
      method === "turn/start" && socket && p._kiteStandalone !== undefined
        ? { socket, value: standaloneDefaults(p._kiteStandalone) }
        : undefined;
    const entryCancelEpoch = this.cancelEpoch;
    const entryTurn = this.turn;
    const checkNotCancelledAcrossBoundary = () => {
      if (this.cancelEpoch !== entryCancelEpoch) {
        throw new Error(method === "turn/steer" ? "turn expired" : "turn interrupted");
      }
      if (
        entryTurn !== undefined &&
        this.turn !== entryTurn &&
        this.lastTurn === entryTurn &&
        this.lastStatus === "interrupted"
      ) {
        throw new Error(method === "turn/steer" ? "turn expired" : "turn interrupted");
      }
      if (this.turn && this.cancelled) {
        throw new Error(method === "turn/steer" ? "turn expired" : "turn interrupted");
      }
    };
    const waitState: {
      waitedTurn: string | undefined;
      waitedForConnect: boolean;
      reconnectAttempts: number;
      checkNotCancelled: () => void;
    } = {
      waitedTurn: undefined,
      waitedForConnect: false,
      reconnectAttempts: 0,
      checkNotCancelled: checkNotCancelledAcrossBoundary,
    };
    while (true) {
      check(!this.closeController.signal.aborted, "harness owner closed");
      checkNotCancelledAcrossBoundary();
      if (
        this.turn &&
        !this.native &&
        !this.warmCatalog &&
        this.connectPromise &&
        !(method === "turn/start" && p._kiteRequireIdle === true)
      ) {
        check(p.threadId === this.info.thread, "harness thread mismatch");
        if (method === "turn/steer") {
          check(p.expectedTurnId === this.turn, "turn expired");
        }
        waitState.waitedTurn = this.turn;
        waitState.waitedForConnect = true;
        const outcome = await this.waitForPendingConnect(this.connectPromise, true);
        if (outcome === "cancelled") {
          throw new Error(method === "turn/steer" ? "turn expired" : "turn interrupted");
        }
        checkNotCancelledAcrossBoundary();
      }
      const execute = async (): Promise<Json | typeof DEFER_ACTIVE_CONNECT> => {
        check(!this.closeController.signal.aborted, "harness owner closed");
        checkNotCancelledAcrossBoundary();
        check(p.threadId === this.info.thread, "harness thread mismatch");
        if (method === "turn/start" && !this.turn) {
          if (
            waitState.waitedTurn &&
            (this.cancelled ||
              (this.lastTurn === waitState.waitedTurn && this.lastStatus === "interrupted"))
          ) {
            throw new Error("turn interrupted");
          }
          if (!this.native && !this.warmCatalog && waitState.waitedForConnect) {
            if (this.connectError) throw this.connectError;
            check(false, "native adapter unavailable");
          }
          if (this.native) {
            if (!this.native.alive()) {
              check(waitState.reconnectAttempts < 2, "native adapter unavailable");
              waitState.reconnectAttempts++;
              await this.ensureConnected(false);
            }
          } else if (!this.warmCatalog || !this.connectPromise) {
            check(waitState.reconnectAttempts < 2, "native adapter unavailable");
            waitState.reconnectAttempts++;
            await this.ensureConnected(false);
          }
          check(!this.closeController.signal.aborted, "harness owner closed");
          checkNotCancelledAcrossBoundary();
        }
        return this.serialize(() => this.submitTurnLocked(method, p, waitState, params));
      };
      const result =
        method === "turn/start"
          ? await locked(join(this.path, "owner.lock"), execute)
          : await execute();
      if (result !== DEFER_ACTIVE_CONNECT) return result;
    }
  }
  private async connect(): Promise<void> {
    check(!this.closeController.signal.aborted, "harness owner closed");
    check(
      !(this.nativeCreated && this.saved === undefined),
      "saved native session context is missing",
    );
    this.assertPinnedCwdAvailable();
    const wasFreshSession = !this.nativeCreated;
    const conf = {
      command: this.info.command,
      cwd: this.pinnedCwd,
      sessionId: this.info.id,
      model: this.info.model,
      route: this.info.route,
      stateDir: this.path,
      event: (v: ObjectValue) => this.event(v),
      permission: (v: ObjectValue) => this.permission(v),
      persist: (v: Json) => {
        if (this.closeController.signal.aborted) return;
        atomic(join(this.path, "native.json"), v);
        this.saved = v;
        this.nativeCreated = true;
      },
      onDeliver: () => this.activeOnDeliver?.(),
      ...(this.saved === undefined ? {} : { saved: this.saved }),
    };
    const connected = await connectHarness(this.info.provider, conf, this.closeController.signal);
    if (this.closeController.signal.aborted) {
      connected.close();
      await waitForAdapterExit(connected);
      throw new Error("harness owner closed");
    }
    if (wasFreshSession && this.todoContextState === undefined) {
      const initialTodo = renderTodoContext({ cwd: this.pinnedCwd, sessionId: this.info.id });
      if (initialTodo) {
        this.todoContextState = createInitialTodoSessionState(initialTodo);
      }
    }
    const previous = this.native;
    this.native = connected;
    if (previous && previous !== connected) {
      try {
        previous.close();
      } catch {
        /* best-effort cleanup of superseded native adapter */
      }
    }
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
  private validateSelection(
    candidate: [string, string, Record<string, string>] | undefined,
  ): [string, string, Record<string, string>] | undefined {
    if (!candidate) return undefined;
    const [savedModel, savedEffort, savedSettings] = candidate;
    const row = this.effectiveModels.find((r) => r.model === savedModel);
    if (!row) return undefined;
    const efforts = row.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    if (!efforts.includes(savedEffort) && (efforts.length > 0 || savedEffort !== "")) {
      return undefined;
    }
    const validSettings: Record<string, string> = {};
    for (const [id, value] of Object.entries(savedSettings)) {
      const liveSetting = this.effectiveSettings.find((setting) => setting.id === id);
      if (!liveSetting || !liveSetting.options.some((option) => option.value === value)) continue;
      // Never let an older cached selection silently widen a stricter live tool_permission ("default" -> "turbo").
      if (id === "tool_permission" && liveSetting.currentValue === "default" && value === "turbo") {
        validSettings[id] = "default";
        continue;
      }
      validSettings[id] = value;
    }
    return [savedModel, savedEffort, validSettings];
  }
  private reconcileSelectionAfterConfigureFailure(): void {
    if (!this.native?.alive()) {
      this.selection = undefined;
      this.selectionNative = undefined;
      return;
    }
    if (!this.selection) return;
    const liveSettings: Record<string, string> = {};
    for (const entry of this.native.settings ?? []) {
      liveSettings[entry.id] = entry.currentValue;
    }
    this.selection = [this.selection[0], this.selection[1], liveSettings];
    this.selectionNative = this.native;
  }
  private activeSettings(): Record<string, string> {
    const out: Record<string, string> =
      !this.native && this.preservedSettings ? { ...this.preservedSettings } : {};
    for (const entry of this.native?.settings ?? this.warmSettings) {
      out[entry.id] = entry.currentValue;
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
    this.lastStateMetaJson = this.stateMetaJson(sessionSettings);
    const terminalMeta = !this.turn;
    atomic(join(this.path, "state.json"), {
      protocol: 2,
      status,
      revision: this.revision,
      pid: process.pid,
      start_ticks: startTicks(process.pid),
      turn_id: this.lastTurn ?? null,
      ...(this.pinnedCwdMustExist ? { resolved_cwd: this.pinnedCwd } : {}),
      ...(this.pinnedCwdMustExist &&
      this.pinnedCwdDev !== undefined &&
      this.pinnedCwdIno !== undefined
        ? { resolved_cwd_dev: this.pinnedCwdDev, resolved_cwd_ino: this.pinnedCwdIno }
        : {}),
      ...(this.pinnedCwdMustExist && this.pinnedCwdBirthtimeNs !== undefined
        ? { resolved_cwd_birthtime_ns: this.pinnedCwdBirthtimeNs }
        : {}),
      native_created: this.nativeCreated,
      native_delivered: this.nativeDelivered,
      ...(this.legacyMigrationPending ? { legacy_migration_pending: true } : {}),
      ...(this.legacyMigrationPending && this.legacyMigrationBytes !== undefined
        ? { legacy_migration_bytes: this.legacyMigrationBytes }
        : {}),
      ...(terminalMeta && this.lastStatus ? { last_turn_status: this.lastStatus } : {}),
      ...(terminalMeta && this.lastError ? { last_error: this.lastError } : {}),
      ...(terminalMeta && this.recoveredInterruption ? { interrupted_recovery: true } : {}),
      ...(this.pendingRecoveryContext ? { recovery_context: this.pendingRecoveryContext } : {}),
      ...(this.todoContextState ? { todo_context_state: this.todoContextState } : {}),
      ...(this.turn && this.turnBaseline ? { turn_baseline: this.turnBaseline } : {}),
      ...(Object.keys(sessionSettings).length ? { session_settings: sessionSettings } : {}),
    });
  }
  private permission(request: ObjectValue): void {
    this.flushStream(true);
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
          ...approvalFields(tool, this.pinnedCwd),
          availableDecisions: ["accept", "decline"],
        },
      });
  }
  private writeRecordDirect(id: string, payload: ObjectValue, type = "response_item"): void {
    const line = `${JSON.stringify({ id, type, timestamp: new Date().toISOString(), payload })}\n`;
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
  private record(id: string, payload: ObjectValue, type = "response_item"): void {
    // Preserve strict chronological ordering: never write a newer record ahead of
    // an earlier unpersisted record. Attempt to drain first.
    if (this.unpersistedRecords.length > 0 && !this.flushPendingRecords()) {
      throw new Error("Cannot persist harness history; earlier records pending");
    }
    this.writeRecordDirect(id, payload, type);
  }
  private nextMessageRevision(id: string): number {
    const next = (this.messageRevisions.get(id) ?? 0) + 1;
    this.messageRevisions.set(id, next);
    if (this.stream?.id === id) this.stream.revision = next;
    return next;
  }

  private persistMessagePayload(
    role: "user" | "assistant",
    value: Json | undefined,
    skillNames?: string[],
    streamMeta?: { revision: number; final: boolean; rawText?: string },
  ): { content: ObjectValue[]; payload?: ObjectValue } {
    const content = projectContent(value, this.pinnedCwd);
    if (!content.length) return { content };
    const rawMeta =
      streamMeta?.rawText !== undefined
        ? {
            _kite_stream_raw_bytes: Buffer.byteLength(streamMeta.rawText, "utf8"),
            _kite_stream_raw_sha256: sha256(streamMeta.rawText),
          }
        : {};
    return {
      content,
      payload: {
        type: "message",
        role,
        content,
        _kite_content_fingerprint: contentFingerprint(value),
        _kite_skill_names: skillNames,
        ...(streamMeta
          ? {
              _kite_stream_revision: streamMeta.revision,
              _kite_stream_final: streamMeta.final,
              ...rawMeta,
            }
          : {}),
      },
    };
  }
  private persistMessage(
    id: string,
    role: "user" | "assistant",
    value: Json | undefined,
    skillNames?: string[],
  ): ObjectValue[] {
    const { content, payload } = this.persistMessagePayload(role, value, skillNames);
    if (payload) this.record(id, payload);
    return content;
  }

  private userMessage(blocks: NativeBlock[], id: string = crypto.randomUUID()): void {
    this.flushStream();
    // Keep the original text and fingerprint. An empty list distinguishes a typed
    // $name from legacy history that did not record the picker selection.
    const names = blocks.flatMap((block) => (block.type === "skill" ? [block.name] : []));
    const text =
      textContent(blocks) || (names.length ? names.map((name) => `$${name}`).join(" ") : "");
    this.persistMessage(id, "user", text, names);
  }

  private notePersistenceFailure(): void {
    this.persistenceError = {
      message: "Cannot persist harness history; check free disk space before continuing",
    };
  }

  private retainUnpersisted(id: string, payload: ObjectValue, type = "response_item"): void {
    // Keep strict chronological order; never reorder a newer entry before an older failure.
    if (this.unpersistedRecords.length >= 64) {
      this.droppedRecord = true;
      this.notePersistenceFailure();
      return;
    }
    this.unpersistedRecords.push({ id, type, payload });
  }

  private flushPendingRecords(): boolean {
    while (this.unpersistedRecords.length > 0) {
      const next = this.unpersistedRecords[0];
      if (!next) break;
      try {
        this.writeRecordDirect(next.id, next.payload, next.type);
        this.unpersistedRecords.shift();
      } catch {
        this.notePersistenceFailure();
        return false;
      }
    }
    if (!this.droppedRecord) {
      this.persistenceError = undefined;
      return true;
    }
    return false;
  }

  private assistantMessage(value: Json | undefined, id: string = crypto.randomUUID()): void {
    if (this.stream?.id === id) {
      if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
      this.checkpointTimer = undefined;
      this.stream = undefined;
    } else {
      this.flushStream(true);
    }
    const revision = this.nextMessageRevision(id);
    const { content, payload } = this.persistMessagePayload("assistant", value, undefined, {
      revision,
      final: true,
    });
    if (payload) {
      try {
        this.record(id, payload);
      } catch {
        // Never swallow persistence failure or reorder later records ahead of this message.
        this.notePersistenceFailure();
        this.retainUnpersisted(id, payload);
      }
    }
    if (content.length) {
      const projected = textContent(content);
      const previewTrimmed = projected.trim();
      if (previewTrimmed) {
        this.lastTurnAssistantPreview = [...previewTrimmed].slice(0, 120).join("");
      }
      const emitted = this.emittedTexts.get(id);
      const sameAsEmitted =
        emitted !== undefined &&
        (emitted === projected ||
          emitted === textContent(value) ||
          (textBlockCount(value) > 1 && emitted === textContentJoined(value)));
      const live = truncateUtf8(sameAsEmitted ? emitted : projected, LIVE_ITEM_MAX_BYTES);
      this.notify("item/completed", {
        ...(this.turn ? { turnId: this.turn } : {}),
        item: {
          id,
          type: "agentMessage",
          text: live.text,
          streamRevision: revision,
          streamFinal: true,
          ...(live.truncated ? { truncated: true } : {}),
        },
      });
    }
  }

  private flushStream(swallowErrors = false): void {
    if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
    this.checkpointTimer = undefined;
    const pending = this.stream;
    if (!pending) return;
    const revision = this.nextMessageRevision(pending.id);
    const { content, payload } = this.persistMessagePayload(
      "assistant",
      pending.content,
      undefined,
      { revision, final: true },
    );
    if (payload) {
      try {
        this.record(pending.id, payload);
      } catch (error) {
        this.notePersistenceFailure();
        if (!swallowErrors) throw error;
        // Retain the unpersisted payload in chronological order instead of dropping it.
        this.retainUnpersisted(pending.id, payload);
        this.stream = undefined;
        if (content.length) {
          const raw =
            this.emittedTexts.get(pending.id) ??
            (textContent(pending.content) || textContent(content));
          const live = truncateUtf8(raw, LIVE_ITEM_MAX_BYTES);
          this.notify("item/completed", {
            ...(this.turn ? { turnId: this.turn } : {}),
            item: {
              id: pending.id,
              type: "agentMessage",
              text: live.text,
              streamRevision: revision,
              streamFinal: true,
              ...(live.truncated ? { truncated: true } : {}),
              failed: true,
            },
          });
        }
        return;
      }
    }
    this.stream = undefined;
    if (content.length) {
      const raw =
        this.emittedTexts.get(pending.id) ?? (textContent(pending.content) || textContent(content));
      const previewTrimmed = (textContent(content) || raw).trim();
      if (previewTrimmed) {
        this.lastTurnAssistantPreview = [...previewTrimmed].slice(0, 120).join("");
      }
      const live = truncateUtf8(raw, LIVE_ITEM_MAX_BYTES);
      this.notify("item/completed", {
        ...(this.turn ? { turnId: this.turn } : {}),
        item: {
          id: pending.id,
          type: "agentMessage",
          text: live.text,
          streamRevision: revision,
          streamFinal: true,
          ...(live.truncated ? { truncated: true } : {}),
        },
      });
    }
  }

  private checkpoint(): void {
    const pending = this.stream;
    if (!pending || !pending.unsavedBytes) return;
    const text = string(optionalObject(pending.content.at(-1)).text);
    // Stamp exact live-emitted bytes (matching Rust s.text byte-for-byte across all adapters,
    // including ACP/DSH multi-block streams with empty media deltas).
    const rawFull = this.emittedTexts.get(pending.id) ?? textContent(pending.content);
    // Keep the checkpoint revision aligned with the current live stream revision
    // so subsequent deltas/replaces strictly supersede this checkpoint.
    const revision = pending.revision;
    // Progress rows are private to the history reader. A normal response_item
    // supersedes the whole contiguous run at every ordering boundary.
    this.record(
      pending.id,
      {
        text: text.slice(pending.savedChars),
        _kite_stream_revision: revision,
        _kite_stream_final: false,
        _kite_stream_raw_bytes: Buffer.byteLength(rawFull, "utf8"),
        _kite_stream_raw_sha256: sha256(rawFull),
        ...(pending.savedChars
          ? {}
          : { prefix: projectContent(pending.content.slice(0, -1), this.pinnedCwd) }),
      },
      "kite_stream",
    );
    pending.savedChars = text.length;
    pending.unsavedBytes = 0;
  }

  private streamMessage(id: string, value: Json | undefined, delta: string): void {
    if (this.stream && this.stream.id !== id) this.flushStream(true);
    const revision = this.nextMessageRevision(id);
    if (!this.startedMessages.has(id)) {
      this.startedMessages.add(id);
      this.emittedTexts.set(id, "");
      this.notify("item/started", {
        ...(this.turn ? { turnId: this.turn } : {}),
        item: {
          id,
          type: "agentMessage",
          text: "",
          streamRevision: revision,
          streamFinal: false,
        },
      });
    }
    const emitted = (this.emittedTexts.get(id) ?? "") + delta;
    this.emittedTexts.set(id, emitted);
    if (!Array.isArray(value) || optionalObject(value.at(-1)).type !== "text") {
      // Capture media while its source still exists. The adapter supplies the
      // complete ordered block list including any pending text for this ID.
      // Stamp the exact pre-projection live-emitted text boundary before projectContent runs.
      const { payload } = this.persistMessagePayload("assistant", value, undefined, {
        revision,
        final: false,
        rawText: emitted,
      });
      if (payload) {
        try {
          this.record(id, payload);
        } catch {
          this.notePersistenceFailure();
          this.retainUnpersisted(id, payload);
        }
      }
      this.stream = undefined;
      if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
      this.checkpointTimer = undefined;
    } else {
      if (!this.stream) {
        this.stream = {
          id,
          content: value,
          blockCount: value.length,
          savedChars: 0,
          unsavedBytes: 0,
          revision,
        };
      } else if (value.length !== this.stream.blockCount) {
        // A new trailing text block appeared after an intermediate non-text block;
        // reset savedChars so the next checkpoint emits a fresh prefix rather than
        // slicing the new block by the previous block's character count.
        this.stream.content = value;
        this.stream.blockCount = value.length;
        this.stream.savedChars = 0;
        this.stream.revision = revision;
      } else {
        this.stream.content = value;
        this.stream.revision = revision;
      }
      if (
        this.stream.capped ||
        Buffer.byteLength(emitted, "utf8") > LIVE_ITEM_MAX_BYTES ||
        Buffer.byteLength(textContent(value), "utf8") > LIVE_ITEM_MAX_BYTES
      ) {
        this.stream.capped = true;
        this.stream.replaced = false;
      }
      this.stream.unsavedBytes += Buffer.byteLength(delta);
      if (this.stream.unsavedBytes >= CHECKPOINT_BYTES) {
        try {
          this.checkpoint();
        } catch {
          /* retain unsavedBytes for retry or final flush */
        }
      }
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
    this.notify("item/agentMessage/delta", {
      turnId: this.turn,
      itemId: id,
      delta,
      streamRevision: revision,
      streamFinal: false,
    });
  }

  private replaceStreamMessage(id: string, value: Json | undefined): void {
    if (this.stream && this.stream.id !== id) this.flushStream(true);
    this.startedMessages.add(id);
    const revision = this.nextMessageRevision(id);
    const raw = textContent(value);
    const live = truncateUtf8(raw, LIVE_ITEM_MAX_BYTES);
    // Mutual exclusion invariant: only an uncapped authoritative snapshot carries `replace: true`.
    // Once truncated/capped (> 512 KiB), persisted history must win over the live preview.
    const canReplace = !live.truncated;
    // Always record the full uncorrected text so thread/resume, checkpoints, and subsequent
    // deltas never replay stale pre-replace text or start from "".
    this.emittedTexts.set(id, raw);
    this.stream = {
      id,
      content: Array.isArray(value) ? value : [],
      blockCount: Array.isArray(value) ? value.length : 0,
      savedChars: 0,
      unsavedBytes: 0,
      revision,
      replaced: canReplace,
      capped: live.truncated,
    };
    if (this.checkpointTimer) clearTimeout(this.checkpointTimer);
    this.checkpointTimer = undefined;
    this.notify("item/started", {
      ...(this.turn ? { turnId: this.turn } : {}),
      item: {
        id,
        type: "agentMessage",
        text: canReplace ? live.text : "",
        streamRevision: revision,
        streamFinal: false,
        ...(canReplace ? { replace: true } : { capped: true }),
      },
    });
  }

  private event(value: ObjectValue): void {
    const data = optionalObject(value.data);
    if (value.type === "session/title") {
      // Metadata can arrive between deltas. It must not flush the stream.
      const { id, provider, thread } = this.info;
      void acceptSessionTitle(
        id,
        { source: "kite:harness", agent: provider, kind: "id", value: thread },
        optionalString(data.title),
      ).catch(() => false);
      return;
    }
    if (value.type === "assistant/message") {
      const id = `${this.epoch}:${value.seq ?? crypto.randomUUID()}`;
      const content = optionalObject(data.message).content;
      if (typeof data.delta === "string") this.streamMessage(id, content, data.delta);
      else if (data.replace === true) this.replaceStreamMessage(id, content);
      else this.assistantMessage(content, id);
      return;
    }
    this.flushStream(true);
    if (value.type === "tool/call" || value.type === "tool/update") {
      const id = `${this.turn}:${data.callId}`;
      const name = optionalString(data.name) || "tool";
      const title = optionalString(data.title) || undefined;
      const kind = optionalString(data.kind) || undefined;
      const locations = normalizeAcpLocations(data.locations);
      const rawArgs =
        typeof data.arguments === "string" ? data.arguments : JSON.stringify(data.arguments ?? {});
      const liveArgs =
        Buffer.byteLength(rawArgs, "utf8") <= INLINE_TOOL_BYTES
          ? rawArgs
          : JSON.stringify(previewArguments(rawArgs, name));
      let command: string | undefined;
      try {
        const parsed = optionalObject(parse(liveArgs));
        command =
          optionalString(parsed.command) ||
          optionalString(parsed.cmd) ||
          optionalString(parsed.CommandLine) ||
          undefined;
      } catch {
        // Other native tools may report arguments as plain text.
      }
      const itemType = toolItemType(name, kind);
      this.toolMeta.set(id, { type: itemType, name });
      const callRecord: ObjectValue = {
        type: "function_call",
        call_id: id,
        name,
        ...(title ? { title } : {}),
        ...(kind ? { kind } : {}),
        ...(locations ? { locations } : {}),
        arguments: rawArgs,
      };
      try {
        this.record(id, callRecord);
      } catch {
        // Externalize oversized arguments rather than letting an uncaught write kill the adapter.
        const fallbackRecord: ObjectValue = { ...callRecord, arguments: liveArgs };
        try {
          fallbackRecord._kite_arguments_file = storeToolText(
            truncateUtf8(rawArgs, MAX_FILE).text,
            "arguments.txt",
          );
        } catch {
          /* continue with bounded preview */
        }
        try {
          this.record(id, fallbackRecord);
        } catch {
          this.notePersistenceFailure();
          this.retainUnpersisted(id, fallbackRecord);
        }
      }
      this.notify(value.type === "tool/update" ? "item/updated" : "item/started", {
        turnId: this.turn,
        item: {
          id,
          type: itemType,
          name,
          ...(title ? { title } : {}),
          ...(kind ? { kind } : {}),
          ...(locations ? { locations } : {}),
          arguments: liveArgs,
          ...(command ? { command } : {}),
        },
      });
      if (value.type === "tool/call") {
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
      }
    } else if (value.type === "tool/result") {
      const m = optionalObject(data.message),
        id = `${this.turn}:${m.toolCallId ?? m.callId ?? ""}`;
      const output = textContent(m.content);
      const retained = tailText(output, 128 * 1024);
      const meta = this.toolMeta.get(id);
      const projectedOutput = projectContent(m.content, this.pinnedCwd);
      const resultPayload: ObjectValue = {
        type: "function_call_output",
        call_id: id,
        output: projectedOutput,
        failed: Boolean(m.isError),
        exitCode: typeof m.exitCode === "number" ? m.exitCode : undefined,
      };
      if (Buffer.byteLength(JSON.stringify(resultPayload), "utf8") > 2 * 1024 * 1024) {
        const anchor = extractOutputAnchor(output);
        const nonText = projectedOutput.filter((block) => typeof block.text !== "string");
        resultPayload.output = anchor ? [{ type: "text", text: anchor }, ...nonText] : nonText;
        try {
          resultPayload._kite_output_file = storeToolText(
            truncateUtf8(output, MAX_FILE).text,
            "output.txt",
          );
        } catch {
          /* keep truncated inline anchor */
        }
      }
      try {
        this.record(`${id}:result`, resultPayload);
      } catch {
        // Fallback: persist compact output so large tool results never tear down the subprocess.
        const compactResult: ObjectValue = {
          type: "function_call_output",
          call_id: id,
          output: [{ type: "text", text: retained }],
          failed: Boolean(m.isError),
          exitCode: typeof m.exitCode === "number" ? m.exitCode : undefined,
        };
        try {
          this.record(`${id}:result`, compactResult);
        } catch {
          this.notePersistenceFailure();
          this.retainUnpersisted(`${id}:result`, compactResult);
        }
      }
      const truncated = output !== retained;
      this.notify("item/completed", {
        turnId: this.turn,
        item: {
          id,
          type: meta?.type ?? "commandExecution",
          ...(meta?.name ? { name: meta.name } : {}),
          status: m.isError ? "failed" : "completed",
          exitCode: typeof m.exitCode === "number" ? m.exitCode : undefined,
          aggregatedOutput: retained,
          ...(truncated ? { truncated: true } : {}),
          _meta: { outputTruncated: truncated },
        },
      });
    }
  }
  private retryTerminal(): void {
    if (this.unpersistedRecords.length > 0) {
      this.flushPendingRecords();
      if (this.unpersistedRecords.length > 0) {
        throw new Error("Cannot persist harness history; earlier records pending");
      }
    }
    if (this.missingTerminal) {
      // Retry only the uncommitted history, never the model request or an approval.
      this.turnBoundary(
        this.missingTerminal.turn,
        this.missingTerminal.type,
        this.missingTerminal.failed,
        this.missingTerminal.error,
      );
      this.missingTerminal = undefined;
      // The failed boundary for the overflowing turn is now durably recorded;
      // clear the per-turn overflow latch so subsequent turns can succeed.
      this.droppedRecord = false;
      this.persistenceError = undefined;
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

  private queueCatalogNote(
    input: { preview?: string | undefined; title?: string | undefined; activity: boolean },
    activityMs: number,
  ): void {
    const task = this.catalogNoteTail.then(() =>
      noteSession(this.info.id, input, {
        requireExistingCatalog: true,
        activityMs,
      }).catch(() => null),
    );
    this.catalogNoteTail = task;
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
    // Drain any buffered stream & pending records in strict original chronological order
    // BEFORE determining the final terminal status and writing the turn boundary.
    this.flushStream(true);
    const drained = this.flushPendingRecords();
    if (!drained || this.persistenceError || this.droppedRecord) {
      const diskError = this.persistenceError ?? {
        message: "Cannot persist harness history; check free disk space before continuing",
      };
      if (status === "completed") {
        status = "failed";
        error = diskError;
        errorObj = diskError;
        recoveredInterruption = false;
      }
      const boundaryType: "task_complete" | "task_aborted" =
        status === "interrupted" ? "task_aborted" : "task_complete";
      // If the queue itself drained (only overflow latch remained), try confirming the
      // failed boundary right away and reset the per-turn overflow latch on success.
      if (this.unpersistedRecords.length === 0) {
        try {
          this.turnBoundary(turn, boundaryType, true, diskError);
          this.missingTerminal = undefined;
          this.droppedRecord = false;
          this.persistenceError = undefined;
        } catch {
          this.missingTerminal = {
            turn,
            type: boundaryType,
            failed: true,
            error: diskError,
          };
        }
      } else {
        // Do NOT write task_complete(failed=false) ahead of unpersisted records; defer
        // the failed terminal boundary until earlier records flush cleanly.
        this.missingTerminal = {
          turn,
          type: boundaryType,
          failed: true,
          error: diskError,
        };
      }
    } else {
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
    }
    if (drained && !this.droppedRecord) {
      this.persistenceError = undefined;
    }
    this.lastTurn = turn;
    this.lastStatus =
      status === "failed" ? "failed" : status === "interrupted" ? "interrupted" : "completed";
    if (this.lastStatus === "interrupted") {
      this.cancelEpoch++;
    }
    this.lastError = errorObj;
    this.recoveredInterruption = recoveredInterruption;
    this.turn = undefined;
    this.activeParams = undefined;
    this.activeSelection = undefined;
    this.startedMessages.clear();
    this.messageRevisions.clear();
    this.emittedTexts.clear();
    this.toolMeta.clear();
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
    const finalPreview = this.lastTurnAssistantPreview;
    this.lastTurnAssistantPreview = "";
    if (!this.closeController.signal.aborted) {
      this.queueCatalogNote(
        {
          ...(finalPreview ? { preview: finalPreview } : {}),
          activity: true,
        },
        Date.now(),
      );
    }
    if (status === "completed" && !this.closeController.signal.aborted) {
      void maybeGenerateFallbackTitle({
        sessionId: this.info.id,
        provider: this.info.provider,
        reference: {
          source: "kite:harness",
          agent: this.info.provider,
          kind: "id",
          value: this.info.thread,
        },
        cwd: this.pinnedCwd,
        historyFile: join(this.path, "history.jsonl"),
        models: this.native?.models ?? this.warmCatalog?.models,
        command: this.info.command,
        route: this.info.route,
        signal: this.closeController.signal,
      }).catch(() => false);
    }
  }
  private turnBoundary(turn: string, type: string, failed = false, error?: ObjectValue): void {
    this.flushStream();
    this.record(
      `${turn}:${type}`,
      { type, turn_id: turn, failed, ...(error ? { error } : {}) },
      "event_msg",
    );
  }
  private async run(
    first: Queued,
    turn: string,
    isolatedAutoSetting?: readonly [string, string],
  ): Promise<void> {
    let current = first;
    let bootFailed = false;
    try {
      while (true) {
        let [blocks, model, effort, settings] = current;
        const rawUserIntent = textContent(blocks);
        if (!this.native?.alive()) {
          try {
            await this.ensureConnected(true);
          } catch (error) {
            if (!(error instanceof TurnCancelled) && !(error instanceof RpcTimeoutError)) {
              bootFailed = true;
            }
            throw error;
          }
          if (this.closeController.signal.aborted || this.turn !== turn) return;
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
        if (isolatedAutoSetting) {
          const [settingId, autoValue] = isolatedAutoSetting;
          const liveSetting = this.effectiveSettings.find((entry) => entry.id === settingId);
          check(
            liveSetting?.currentValue === autoValue,
            "provider has not enabled an isolated automatic permission mode",
          );
          isolatedAutoSetting = undefined;
        }
        try {
          this.assertPinnedCwdAvailable();
          await this.adapter.configure?.(settings);
        } catch (error) {
          this.reconcileSelectionAfterConfigureFailure();
          throw error;
        }
        if (this.closeController.signal.aborted || this.turn !== turn) return;
        if (this.cancelled) {
          this.reconcileSelectionAfterConfigureFailure();
          throw new TurnCancelled();
        }
        this.selection = [model, effort, settings];
        this.selectionNative = this.native;
        this.activeSelection = [model, effort, settings];
        const usedMigration = Boolean(this.migration);
        if (this.migration) {
          blocks = [
            {
              type: "text",
              text: `Earlier public conversation (context only):\n${this.migration}`,
            },
            ...blocks,
          ];
        }
        let stateSynced = false;
        const usedRecovery = Boolean(this.pendingRecoveryContext);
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
        const todoRefresh = renderTodoRefreshBlock(
          { cwd: this.pinnedCwd, sessionId: this.info.id, userIntent: rawUserIntent },
          this.todoContextState,
          usedRecovery,
        );
        if (todoRefresh) {
          this.todoContextState = todoRefresh.nextState;
          if (todoRefresh.block) {
            blocks = [...blocks, { type: "text", text: todoRefresh.block }];
          }
          try {
            this.state(this.pending.size ? "blocked" : "working");
            stateSynced = true;
          } catch {
            /* retain in-memory todoContextState; finish() will sync state.json */
          }
        }
        if (!stateSynced && this.stateMetaJson() !== this.lastStateMetaJson) {
          this.state(this.pending.size ? "blocked" : "working");
        }
        let delivered = false;
        const markDelivered = () => {
          if (delivered || this.closeController.signal.aborted || this.turn !== turn) return;
          delivered = true;
          this.nativeDelivered = true;
          if (usedMigration || this.legacyMigrationPending) {
            this.migration = undefined;
            this.legacyMigrationPending = false;
            this.legacyMigrationBytes = undefined;
          }
          if (this.stateMetaJson() !== this.lastStateMetaJson) {
            try {
              this.state(this.pending.size ? "blocked" : "working");
            } catch {
              /* retain in-memory markers; finish() will persist state.json */
            }
          }
        };
        let output: string | undefined;
        this.assertPinnedCwdAvailable();
        this.activeOnDeliver = markDelivered;
        try {
          output = await this.adapter.run(blocks, model, effort);
        } finally {
          if (this.activeOnDeliver === markDelivered) this.activeOnDeliver = undefined;
        }
        if (this.closeController.signal.aborted || this.turn !== turn) return;
        markDelivered();
        this.flushStream();
        if (output !== undefined) this.assistantMessage(output);
        const next = await this.serialize(() => {
          if (this.turn !== turn) return undefined;
          const pending = !this.cancelled ? this.queued[0] : undefined;
          if (pending) {
            const remaining = this.queued.slice(1);
            atomic(join(this.path, "queued.json"), remaining);
            this.queued = remaining;
            this.queuedDirty = false;
            this.activeSelection = [pending[1], pending[2], pending[3]];
            this.activeParams = this.queuedParams.get(pending);
            this.queuedParams.delete(pending);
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
        const interrupted = this.cancelled || error instanceof TurnCancelled;
        this.finish(
          turn,
          interrupted ? "interrupted" : "failed",
          interrupted
            ? null
            : {
                message:
                  error instanceof RpcTimeoutError
                    ? "Harness turn timed out; inspect the conversation before continuing"
                    : error instanceof AntigravityUpstreamError
                      ? error.message
                      : error instanceof Error &&
                          (error.message === "pinned session working directory unavailable" ||
                            error.message === "saved native session context is missing")
                        ? error.message
                        : bootFailed
                          ? this.initFailureMessage()
                          : "Harness turn failed; inspect the conversation before retrying",
              },
        );
      });
    }
  }
  request(method: string, p: ObjectValue, socket?: Socket): Promise<Json> {
    if (this.closeController.signal.aborted) {
      return Promise.reject(new Error("harness owner closed"));
    }
    if (method === "_kite/standalone-params") {
      check(p.threadId === this.info.thread, "harness thread mismatch");
      const active = this.activeParams;
      return Promise.resolve(active && !active.socket.destroyed ? active.value : null);
    }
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
      if (this.warmUsageRequest) return this.warmUsageRequest;
      if (this.native?.alive() && this.native.rateLimits) {
        try {
          this.assertPinnedCwdAvailable();
        } catch (error) {
          return Promise.reject(error);
        }
        return this.native.rateLimits();
      }
      if ((!this.native || !this.native.alive()) && this.info.provider === "antigravity") {
        try {
          this.assertPinnedCwdAvailable();
        } catch (error) {
          return Promise.reject(error);
        }
        this.warmUsageRequest = readAntigravityUsage(
          this.info.command,
          this.pinnedCwd,
          this.closeController.signal,
        ).finally(() => {
          this.warmUsageRequest = undefined;
        });
        return this.warmUsageRequest;
      }
      return Promise.reject(new Error("unsupported harness operation"));
    }
    if (method === "skills/list") {
      const canSupportSkills =
        Boolean(this.native?.skills) ||
        Boolean(this.warmCatalog) ||
        (!this.native && this.info.provider === "antigravity");
      if (!canSupportSkills) return Promise.reject(new Error("unsupported harness operation"));
      let cwds: string[];
      try {
        cwds = array(p.cwds).map(string);
        check(
          cwds.length > 0 && cwds.length <= 16 && cwds.every((cwd) => cwd.startsWith("/")),
          "invalid skill working directories",
        );
      } catch (error) {
        return Promise.reject(error);
      }
      try {
        this.assertPinnedCwdAvailable();
      } catch (error) {
        return Promise.reject(error);
      }
      if (this.native?.skills) return this.native.skills(cwds);
      if (this.warmCatalog?.skills !== undefined) {
        const items = this.warmCatalog.skills;
        const sessionCwd = this.warmCatalogCwd ?? this.pinnedCwd;
        return Promise.resolve({
          data: cwds.map((cwd) => {
            const matched = normalizeCwd(cwd) === sessionCwd;
            return {
              cwd,
              skills: matched ? items.map((item) => ({ ...item })) : [],
              errors: matched
                ? []
                : [{ message: "skills are only available for the session working directory" }],
            };
          }),
        });
      }
      return (async () => {
        const startGen = this.connectGeneration;
        const pending =
          this.connectPromise ??
          this.lockedConnectPromise ??
          (!this.native &&
          !this.turn &&
          this.connectGeneration === startGen &&
          this.info.provider === "antigravity"
            ? this.startLockedConnect(startGen)
            : undefined);
        if (pending) await pending;
        check(!this.closeController.signal.aborted, "harness owner closed");
        this.assertPinnedCwdAvailable();
        if (this.native?.skills) return this.native.skills(cwds);
        if (this.connectError) throw this.connectError;
        throw new Error(
          this.native ? "unsupported harness operation" : "native adapter unavailable",
        );
      })();
    }
    if (method === "initialize") {
      return this.initializeRequest();
    }
    if (method === "thread/turns/list") {
      return this.turnsListRequest(p);
    }
    if (method === "turn/interrupt") {
      return this.interruptTurnRequest(p);
    }
    if (method === "model/list" || method === "config/read") {
      return this.readCatalog(method);
    }
    if (method === "turn/start" || method === "turn/steer") {
      return this.submitTurn(method, p, socket);
    }
    return this.serialize(() => this.requestLocked(method, p, socket));
  }
  private turnsListRequest(p: ObjectValue): Promise<Json> {
    try {
      check(!this.closeController.signal.aborted, "harness owner closed");
      check(p.threadId === this.info.thread, "harness thread mismatch");
      if (!this.turn && (this.missingTerminal || this.queuedDirty || this.stateDirty)) {
        try {
          this.retryTerminal();
        } catch {
          /* best-effort disk heal */
        }
      }
      return Promise.resolve({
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
      });
    } catch (error) {
      return Promise.reject(error);
    }
  }
  private interruptTurnRequest(p: ObjectValue): Promise<Json> {
    try {
      check(!this.closeController.signal.aborted, "harness owner closed");
      check(p.threadId === this.info.thread, "harness thread mismatch");
      check(this.turn && p.turnId === this.turn, "turn expired");
      this.cancelled = true;
      this.cancelEpoch++;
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
      return Promise.resolve({});
    } catch (error) {
      return Promise.reject(error);
    }
  }
  private async requestLocked(method: string, p: ObjectValue, socket?: Socket): Promise<Json> {
    check(!this.closeController.signal.aborted, "harness owner closed");
    if (method === "initialized") return {};
    if (method === "account/read") return { account: null, requiresOpenaiAuth: false };
    if (method === "thread/loaded/list") return { data: [this.info.thread] };
    if (method !== "thread/resume") {
      throw new Error("unsupported harness operation");
    }
    check(p.threadId === this.info.thread, "harness thread mismatch");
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
        const text = this.emittedTexts.get(this.stream.id) ?? textContent(this.stream.content);
        const capped =
          this.stream.capped === true || Buffer.byteLength(text, "utf8") > STREAM_RESUME_MAX_BYTES;
        const canReplace = this.stream.replaced === true && !capped;
        this.notifyClient(socket, "item/started", {
          turnId: this.turn,
          item: {
            id: this.stream.id,
            type: "agentMessage",
            text: capped ? "" : text,
            streamRevision: this.stream.revision,
            streamFinal: false,
            ...(canReplace ? { replace: true } : {}),
            ...(capped ? { capped: true } : {}),
          },
        });
      }
    }
    return {
      thread: { id: this.info.thread, status: { type: this.turn ? "active" : "idle" } },
    };
  }
  private async submitTurnLocked(
    method: "turn/start" | "turn/steer",
    p: ObjectValue,
    waitState: {
      waitedTurn: string | undefined;
      waitedForConnect: boolean;
      checkNotCancelled: () => void;
    },
    params?: InputParams,
  ): Promise<Json | typeof DEFER_ACTIVE_CONNECT> {
    check(!this.closeController.signal.aborted, "harness owner closed");
    waitState.checkNotCancelled();
    check(p.threadId === this.info.thread, "harness thread mismatch");
    if (method === "turn/steer") {
      check(this.turn && p.expectedTurnId === this.turn, "turn expired");
    }
    if (this.turn) {
      check(p._kiteRequireIdle !== true, "remote session already has an active turn");
      if (!this.native && !this.warmCatalog) {
        if (this.connectPromise) {
          waitState.waitedTurn = this.turn;
          waitState.waitedForConnect = true;
          return DEFER_ACTIVE_CONNECT;
        }
        if (this.connectError) throw this.connectError;
        check(false, "native adapter unavailable");
      }
    } else {
      if (
        waitState.waitedTurn &&
        (this.cancelled ||
          (this.lastTurn === waitState.waitedTurn && this.lastStatus === "interrupted"))
      ) {
        throw new Error("turn interrupted");
      }
      if (!this.native && !this.warmCatalog && waitState.waitedForConnect) {
        if (this.connectError) throw this.connectError;
        check(false, "native adapter unavailable");
      }
      if (this.native) {
        if (!this.native.alive()) {
          return DEFER_ACTIVE_CONNECT;
        }
      } else if (!this.warmCatalog || !this.connectPromise) {
        return DEFER_ACTIVE_CONNECT;
      }
      check(!this.closeController.signal.aborted, "harness owner closed");
    }
    const inherited = this.validateSelection(
      this.turn ? (this.activeSelection ?? this.selection) : this.selection,
    );
    const model =
        p.model === undefined || p.model === null || p.model === ""
          ? inherited?.[0] || this.effectiveCurrentModel
          : string(p.model),
      effort =
        p.effort === undefined || p.effort === null
          ? p.model === undefined || p.model === null || p.model === ""
            ? inherited?.[1] || this.effectiveCurrentEffort
            : ""
          : optionalString(p.effort),
      row = this.effectiveModels.find((r) => r.model === model);
    check(row, "model unavailable");
    const efforts = row.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    check(efforts.includes(effort) || (!efforts.length && !effort), "reasoning effort unavailable");
    const blocks = nativeInput(p.input, row, this.effectiveHasSkills),
      liveSettings = this.effectiveSettings,
      explicit = permissionValues(p.sessionSettings, liveSettings),
      // Snapshot before awaiting catalog reconciliation or steer. Queued messages
      // must not pick up permission changes made by earlier entries at execution.
      queuedSettings = this.turn
        ? { ...Object.fromEntries(liveSettings.map((s) => [s.id, s.currentValue])), ...explicit }
        : undefined,
      settings =
        p.sessionSettings === undefined &&
        (p.model === undefined || p.model === null || p.model === "") &&
        inherited
          ? inherited[2]
          : explicit;
    let isolatedAutoSetting: readonly [string, string] | undefined;
    if (method === "turn/start" && p._kiteRequireIdle !== true) {
      const explicitSettings = p.sessionSettings !== undefined;
      const manualPermission =
        explicitSettings &&
        (this.info.provider === "antigravity" || this.info.provider === "pi"
          ? typeof settings.tool_permission === "string" && settings.tool_permission !== "turbo"
          : this.info.provider === "ply"
            ? typeof settings.approval_mode === "string" &&
              settings.approval_mode !== "bypass" &&
              settings.approval_mode !== "auto"
            : false);
      try {
        await reconcileStandaloneDelegationOnHumanTurn({ id: this.info.id }, manualPermission);
      } catch (error) {
        throw new Error("failed to persist standalone session policy", { cause: error });
      }
    } else if (method === "turn/start" && p._kiteRequireIdle === true) {
      const requestedAuto =
        this.info.provider === "antigravity" || this.info.provider === "pi"
          ? settings.tool_permission === "turbo"
            ? (["tool_permission", "turbo"] as const)
            : undefined
          : this.info.provider === "ply"
            ? settings.approval_mode === "bypass" || settings.approval_mode === "auto"
              ? (["approval_mode", settings.approval_mode] as const)
              : undefined
            : undefined;
      const requestedPolicy =
        p._kiteDelegationPolicy === undefined
          ? undefined
          : delegationPolicy(p._kiteDelegationPolicy);
      if (requestedAuto) {
        const targetPolicy = requestedPolicy === "isolated_auto" ? "isolated_auto" : "auto";
        await assertAutoDelegationAuthorized({ id: this.info.id }, targetPolicy);
        if (targetPolicy === "isolated_auto") {
          const [settingId, autoValue] = requestedAuto;
          const liveSetting = this.effectiveSettings.find((entry) => entry.id === settingId);
          check(
            liveSetting?.currentValue === autoValue,
            "provider has not enabled an isolated automatic permission mode",
          );
          isolatedAutoSetting = requestedAuto;
        }
      }
    }
    if (this.turn) {
      check(p._kiteRequireIdle !== true, "remote session already has an active turn");
      check(!this.cancelled && this.appends < 16, "pending input limit reached");
      this.assertPinnedCwdAvailable();
      const delivered =
        Boolean(this.native?.alive()) &&
        this.selectionNative === this.native &&
        same(this.selection, [model, effort, settings]) &&
        !this.queued.length &&
        (await this.adapter.steer(blocks));
      check(!this.closeController.signal.aborted, "harness owner closed");
      if (!delivered) {
        waitState.checkNotCancelled();
        check(!this.cancelled, "turn interrupted");
        const message: Queued = [blocks, model, effort, queuedSettings ?? settings];
        const pending: Queued[] = [...this.queued, message];
        check(
          Buffer.byteLength(JSON.stringify(pending)) <= 36 * 1024 * 1024,
          "pending input exceeds limit",
        );
        atomic(join(this.path, "queued.json"), pending);
        this.queued = pending;
        this.queuedDirty = false;
        if (params && !params.socket.destroyed) this.queuedParams.set(message, params);
      } else if (method === "turn/start") {
        this.activeParams = params?.socket.destroyed ? undefined : params;
      }
      this.appends++;
      this.userMessage(blocks);
      const appendText = textContent(blocks).trim();
      const appendPreview = appendText ? [...appendText].slice(0, 120).join("") : undefined;
      this.queueCatalogNote(
        {
          ...(appendPreview ? { preview: appendPreview } : {}),
          activity: true,
        },
        Date.now(),
      );
      return { turn: { id: this.turn, status: "inProgress" } };
    }
    if (this.native) {
      if (!this.native.alive()) {
        return DEFER_ACTIVE_CONNECT;
      }
      this.assertPinnedCwdAvailable();
      this.retryTerminal();
      this.adapter.prepare();
    } else {
      this.assertPinnedCwdAvailable();
      this.retryTerminal();
    }
    this.activeSelection = [model, effort, settings];
    this.cancelled = false;
    this.appends = 0;
    this.lastTurnAssistantPreview = "";
    this.lastError = undefined;
    this.recoveredInterruption = false;
    const turn = crypto.randomUUID();
    const startedMs = Date.now();
    this.turnBoundary(turn, "task_started");
    this.turn = turn;
    this.activeParams = params?.socket.destroyed ? undefined : params;
    this.turnBaseline = this.captureTurnBaseline();
    try {
      this.state("working");
      this.stateDirty = undefined;
      this.userMessage(blocks, `${turn}:user`);
    } catch (error) {
      this.finish(turn, "failed", { message: "Cannot persist harness input" });
      throw error;
    }
    this.notify("turn/started", { turn: { id: turn } });
    const startText = textContent(blocks).trim();
    const startPreview = startText ? [...startText].slice(0, 120).join("") : undefined;
    this.queueCatalogNote(
      {
        ...(startPreview ? { preview: startPreview } : {}),
        ...(startText ? { title: cleanProvisionalTitle(startText) } : {}),
        activity: true,
      },
      startedMs,
    );
    queueMicrotask(() => {
      void this.run([blocks, model, effort, settings], turn, isolatedAutoSetting);
    });
    return { turn: { id: turn, status: "inProgress" } };
  }
  private response(value: ObjectValue): Promise<void> {
    return this.serialize(async () => {
      check(!this.closeController.signal.aborted, "harness owner closed");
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
  private formatRpcError(error: unknown): { code: number; message: string } {
    if (error instanceof RpcTimeoutError) {
      return { code: -32000, message: "harness request timed out; delivery may have occurred" };
    }
    const message = error instanceof Error ? error.message : "";
    if (
      message === "harness owner closed" ||
      message === "harness connection aborted" ||
      message === "Antigravity quota read aborted"
    ) {
      return { code: -32000, message: "harness owner closed" };
    }
    if (
      message === "saved native session context is missing" ||
      message === "pinned session working directory unavailable"
    ) {
      return { code: -32000, message };
    }
    if (error instanceof Error && this.connectErrors.has(error)) {
      return { code: -32000, message: this.initFailureMessage() };
    }
    if (error instanceof RpcError) {
      return { code: -32000, message: "harness backend request failed" };
    }
    if (SAFE_BACKEND_ERROR_MESSAGES.has(message)) {
      return { code: -32000, message };
    }
    if (message === "unsupported harness operation") {
      return { code: -32601, message };
    }
    if (SAFE_INVALID_PARAMS_MESSAGES.has(message)) {
      return { code: -32602, message };
    }
    return { code: -32602, message: "harness request rejected" };
  }
  private async handleSocketMessage(socket: Socket, value: ObjectValue): Promise<void> {
    try {
      if (!value.method && value.id !== undefined) {
        await this.response(value);
        return;
      }
      const result = await this.request(string(value.method), optionalObject(value.params), socket);
      if (value.id !== undefined) this.send(socket, { id: value.id, result });
    } catch (error) {
      if (value.id !== undefined) {
        this.send(socket, {
          id: value.id,
          error: this.formatRpcError(error),
        });
      }
    }
  }
  attach(socket: Socket): void {
    this.clients.add(socket);
    const inFlight = new Set<Promise<void>>();
    let normalInFlight = 0;
    let controlReadInFlight = 0;
    let priorityInFlight = 0;
    let socketClosed = false;
    let resolveClosed: (() => void) | undefined;
    const closed = new Promise<void>((resolve) => {
      resolveClosed = resolve;
    });
    const onDisconnect = () => {
      socketClosed = true;
      if (this.activeParams?.socket === socket) this.activeParams = undefined;
      for (const message of this.queued) {
        if (this.queuedParams.get(message)?.socket === socket) this.queuedParams.delete(message);
      }
      this.clients.delete(socket);
      resolveClosed?.();
    };
    socket.on("error", onDisconnect);
    socket.on("close", onDisconnect);
    void (async () => {
      try {
        for await (const line of lines(
          Readable.toWeb(socket) as ReadableStream<Uint8Array>,
          RPC_LIMIT,
        )) {
          if (socketClosed || socket.destroyed) break;
          let value: ObjectValue;
          try {
            value = object(parse(line));
          } catch {
            continue;
          }
          const method = typeof value.method === "string" ? value.method : "";
          const lane: "priority" | "controlRead" | "normal" =
            (!value.method && value.id !== undefined) || method === "turn/interrupt"
              ? "priority"
              : method === "thread/turns/list"
                ? "controlRead"
                : "normal";
          const overloaded =
            lane === "priority"
              ? priorityInFlight >= MAX_PRIORITY_INFLIGHT_PER_SOCKET
              : lane === "controlRead"
                ? controlReadInFlight >= MAX_CONTROL_READ_INFLIGHT_PER_SOCKET
                : normalInFlight >= MAX_INFLIGHT_PER_SOCKET;
          if (overloaded) {
            if (value.id !== undefined) {
              this.send(socket, {
                id: value.id,
                error: { code: -32000, message: "too many concurrent harness requests" },
              });
            }
            continue;
          }
          if (lane === "priority") priorityInFlight++;
          else if (lane === "controlRead") controlReadInFlight++;
          else normalInFlight++;
          const task = this.handleSocketMessage(socket, value).finally(() => {
            if (lane === "priority") priorityInFlight--;
            else if (lane === "controlRead") controlReadInFlight--;
            else normalInFlight--;
            inFlight.delete(task);
          });
          inFlight.add(task);
        }
        if (inFlight.size > 0 && !socketClosed && !socket.destroyed) {
          await Promise.race([Promise.allSettled(inFlight), closed]);
        }
      } catch {
        /* only this client disconnects */
      } finally {
        this.clients.delete(socket);
        socket.destroy();
      }
    })();
  }
  shutdown(timeoutMs = 2_000): Promise<void> {
    if (this.shutdownPromise) return this.shutdownPromise;
    this.shutdownPromise = this.runShutdown(timeoutMs);
    return this.shutdownPromise;
  }
  private async runShutdown(timeoutMs: number): Promise<void> {
    const budgetMs = Math.max(0, timeoutMs);
    const deadline = performance.now() + budgetMs;
    const nativeBeforeClose = this.native;
    const pendingConnect = this.connectPromise;
    const pendingInitConnect = this.initConnectPromise;
    const pendingUsage = this.warmUsageRequest;
    this.close();
    const nativeAfterClose = this.native;

    const awaitBounded = async (promise: Promise<unknown> | undefined) => {
      if (!promise) return;
      const remaining = Math.max(0, deadline - performance.now());
      if (remaining <= 0) return;
      let timer: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([
        promise.catch(() => {}),
        new Promise<void>((resolveWait) => {
          timer = setTimeout(resolveWait, remaining);
        }),
      ]);
      if (timer) clearTimeout(timer);
    };

    await awaitBounded(pendingConnect);
    await awaitBounded(pendingInitConnect);
    await awaitBounded(pendingUsage);

    const adapters = new Set<NativeAdapter>(this.dyingAdapters);
    if (nativeBeforeClose) adapters.add(nativeBeforeClose);
    if (nativeAfterClose) adapters.add(nativeAfterClose);
    if (this.native) adapters.add(this.native);

    const sigkillWaitMs = Math.min(500, Math.max(100, Math.floor(budgetMs / 4)));
    for (const adapter of adapters) {
      const remaining = Math.max(0, deadline - performance.now());
      const graceMs = Math.max(0, Math.min(1500, remaining - sigkillWaitMs));
      await waitForAdapterExit(adapter, undefined, graceMs, sigkillWaitMs);
    }
  }
  close(): void {
    this.cancelEpoch++;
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
  clearCallerBinding(process.env);
  process.env.KITE_SESSION_ID = owner.info.id;
  const socket = join(path, "owner.sock");
  let server: ReturnType<typeof createServer> | undefined;
  let socketOwned = false;
  let stopping = false;
  const shutdownAndExit = () => {
    if (stopping) return;
    stopping = true;
    if (server) {
      try {
        server.close();
      } catch {
        /* ignore server close errors during shutdown */
      }
    }
    void owner
      .shutdown()
      .catch(() => {})
      .finally(() => {
        if (socketOwned) {
          try {
            rmSync(socket, { force: true });
          } catch {
            /* ignore socket unlink errors during shutdown */
          }
        }
        process.exit(0);
      });
  };
  process.on("SIGTERM", shutdownAndExit);
  process.on("SIGINT", shutdownAndExit);
  try {
    await owner.initialize();
    if (stopping) {
      await new Promise<void>(() => {});
    }
    rmSync(socket, { force: true });
    server = createServer((s) => owner.attach(s));
    await new Promise<void>((resolve, reject) => {
      server?.once("error", reject);
      server?.listen(socket, () => {
        chmodSync(socket, 0o600);
        socketOwned = true;
        if (stopping) {
          try {
            server?.close();
          } catch {
            /* ignore server close errors during shutdown */
          }
        }
        resolve();
      });
    });
    if (stopping) {
      await new Promise<void>(() => {});
    }
  } catch (error) {
    if (stopping) {
      await new Promise<void>(() => {});
    }
    process.removeListener("SIGTERM", shutdownAndExit);
    process.removeListener("SIGINT", shutdownAndExit);
    await owner.shutdown().catch(() => {});
    throw error;
  }
  await new Promise<void>((resolve) => server?.once("close", resolve));
  if (!stopping) {
    shutdownAndExit();
  }
  await new Promise<void>(() => {});
}
