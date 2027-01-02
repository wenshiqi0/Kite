import { lstatSync, realpathSync } from "node:fs";
import { join } from "node:path";
import {
  array,
  boolean,
  boundedString,
  check,
  delegationPolicy,
  isChatProvider,
  type Json,
  json,
  type ObjectValue,
  object,
  optionalString,
  preferredProviderSelection,
  type RpcMessage,
  remoteSessionState,
  type SessionDelegation,
  type SessionRecord,
  type SessionSelection,
  sessionDelegation,
  sessionParent,
  sessionSelection,
  string,
} from "@kite/protocol";
import {
  ACP_MAX_WAIT_SESSIONS,
  ACP_READ_DEFAULT,
  ACP_READ_LIMIT,
  ACP_READ_MAX_RECENT_TURNS,
  acpCommands,
  acpLimit,
  acpSessionId,
} from "@kite/protocol/acp";
import { home, readJson, sha256, sleep, tryLock } from "@kite/runtime";
import { listening, optionalObject, requirePrivateSocket } from "@kite/runtime/socket";
import type { AcpRepository, KiteAcpOptions } from "./acp";
import {
  type AcpBackend,
  type CwdStatus,
  connectBackend,
  selectModel,
  verifyRevision,
  WorkspacePaths,
  within,
} from "./acp-backend";
import {
  historyAllTurns,
  historyTurn,
  latestHistorySummary,
  selectPreferredHistoryTurn,
} from "./acp-history";
import {
  acpTurnSettings,
  gitWorkspace,
  inspectOwner,
  isActive,
  type OwnerStatus,
  terminalState,
} from "./acp-owner";
import { answerQuestion, type ParentQuestion, parentQuestion } from "./acp-questions";
import {
  acpStateDir,
  boundedRecentTurns,
  boundedTurn,
  type ConversationTurn,
  type DelegatedInteraction,
  delegatedInteraction,
  headText,
  readTodoContextState,
  recentTurns,
  saveTurn,
  type TurnResult,
  tailText,
  writeDelegatedInteraction,
  writeTodoContextState,
} from "./acp-state";
import { cleanProvisionalTitle, noteSession } from "./catalog";
import { backendRpc } from "./codex";
import { sessionDelete } from "./deletion";
import { pinnedHarnessCwd } from "./harness";
import {
  capturePinnedCwdIdentity,
  type PinnedCwdIdentity,
  verifyPinnedCwdIdentity,
} from "./harness-recovery";
import {
  createInitialTodoSessionState,
  kiteSystemPrompt,
  renderTodoContext,
  renderTodoRefreshBlock,
} from "./kite-context";
import { releaseRemoteSession } from "./lifecycle";

const MAX_ACTIVE_TURNS = 32;
const now = () => new Date().toISOString();
const stopReason = (status: string) =>
  status === "interrupted" ? "cancelled" : status === "failed" ? "failed" : "end_turn";

function parseIsoMs(iso: string | undefined): number | undefined {
  if (!iso) return undefined;
  const ms = Date.parse(iso);
  return Number.isFinite(ms) && ms > 0 ? ms : undefined;
}

function maxIso(...values: Array<string | undefined>): string | undefined {
  let bestIso: string | undefined;
  let bestMs = Number.NEGATIVE_INFINITY;
  for (const value of values) {
    const ms = parseIsoMs(value);
    if (ms !== undefined && ms > bestMs) {
      bestMs = ms;
      bestIso = value;
    }
  }
  return bestIso;
}
type SelectedModel = ReturnType<typeof selectModel>;
type Release = () => void;

function selectionForDisk(selected: SelectedModel): SessionSelection {
  return {
    model: selected.model,
    ...(selected.effort ? { effort: selected.effort } : {}),
    ...(selected.serviceTier ? { serviceTier: selected.serviceTier } : {}),
  };
}

type ParentApproval = {
  kind: "approval";
  id: string;
  turnId: string;
  approvalId: string;
  method: string;
  details: ObjectValue;
  decisions: string[];
};
type PendingInteraction = DelegatedInteraction | ParentQuestion | ParentApproval;

interface Turn {
  record: SessionRecord;
  cwd: string;
  pinnedIdentity?: PinnedCwdIdentity;
  selected: SelectedModel;
  policy: SessionDelegation["policy"];
  commands: string[];
  userText: string;
  backend?: AcpBackend;
  id?: string;
  updatedAt: string;
  unlock: Release;
  done: PromiseWithResolvers<TurnResult | undefined>;
  pending: Map<string | number, PendingInteraction>;
  followUps: ParentQuestion[];
  seenForms: Set<string>;
  answering?: string | undefined;
  messages: Map<string, string>;
  tools: Map<string, ObjectValue>;
  truncated: boolean;
  early: RpcMessage[];
  cancelRequested: boolean;
}

function insertTurnChronologically(merged: ConversationTurn[], entry: ConversationTurn): void {
  if (!merged.length) {
    merged.push(entry);
    return;
  }
  const entryMs = parseIsoMs(entry.updatedAt);
  if (entryMs === undefined) {
    // Keep untimestamped cache entries behind known newer turns instead of evicting them.
    merged.unshift(entry);
    return;
  }
  for (let i = 0; i < merged.length; i++) {
    const existingMs = parseIsoMs(merged[i]?.updatedAt);
    if (existingMs !== undefined && existingMs > entryMs) {
      merged.splice(i, 0, entry);
      return;
    }
  }
  merged.push(entry);
}

interface SessionStatus extends OwnerStatus, SessionSelection {
  sessionId: string;
  cwd: string;
  inWorkspace: boolean;
  cwdExists: boolean;
  provider: string;
  updatedAt: string;
  revision: string;
  pendingInteraction?: PendingInteraction;
}

async function nodeAvailable(): Promise<boolean> {
  try {
    const config = object(readJson(join(home(), ".config/kite/node.json")));
    const socket = string(config.socket);
    requirePrivateSocket(socket);
    return await listening(socket);
  } catch {
    return false;
  }
}

/** A gateway retains a subscription to the existing owner independently of WebSocket clients. */
export class AcpControl {
  readonly paths: WorkspacePaths;
  private turns = new Map<string, Turn>();
  private noteTails = new Map<string, Promise<void>>();
  private waiters = new Set<() => void>();
  private workClaims = new Map<symbol, { record: SessionRecord; cwd: string; isolated: boolean }>();
  constructor(
    private options: KiteAcpOptions,
    private repo: AcpRepository,
  ) {
    this.paths = new WorkspacePaths(options.workspaces);
  }

  private queueCatalogNote(
    id: string,
    input: { preview?: string | undefined; title?: string | undefined; activity: boolean },
    activityMs: number,
  ): void {
    const prev = this.noteTails.get(id) ?? Promise.resolve();
    const next = prev
      .then(() =>
        noteSession(id, input, { requireExistingCatalog: true, activityMs }).catch(() => null),
      )
      .then(() => {
        if (this.noteTails.get(id) === next) {
          this.noteTails.delete(id);
        }
      });
    this.noteTails.set(id, next);
  }

  private directory() {
    return this.options.stateDirectory ?? acpStateDir();
  }
  ownsTurn(sessionId: string): boolean {
    return this.turns.has(sessionId);
  }

  private connect(
    record: SessionRecord,
    event: (message: RpcMessage) => void = () => {},
    request: (message: RpcMessage) => void = () => {},
  ) {
    return (
      this.options.backend?.(record, event, request) ??
      connectBackend(record, this.options.terminalPath, event, request)
    );
  }
  private inspect(record: SessionRecord) {
    return this.options.inspect?.(record) ?? inspectOwner(record);
  }
  private pending(turn: Turn): PendingInteraction | undefined {
    const values = [...turn.pending.values()];
    return values.find((p) => p.kind === "approval") ?? values[0] ?? turn.followUps[0];
  }
  private changed(turn?: Turn): void {
    if (turn) turn.updatedAt = now();
    for (const wake of this.waiters) wake();
  }
  private observable(row: SessionRecord): boolean {
    return isChatProvider(row.provider);
  }
  private async observableRecord(id: string): Promise<SessionRecord> {
    const row = (await this.repo.list()).find((entry) => entry.id === id);
    check(row, "session not found");
    check(this.observable(row), `session provider "${row.provider}" is not supported by ACP`);
    return row;
  }
  private inspectRecordCwd(record: SessionRecord): CwdStatus & {
    pinned?: PinnedCwdIdentity;
    identityValid: boolean;
  } {
    let pinned: PinnedCwdIdentity | undefined;
    try {
      pinned = pinnedHarnessCwd(record);
    } catch {
      const inspectedRaw = this.paths.inspectCwd(record.cwd);
      return {
        cwd: record.cwd ?? "",
        cwdExists: false,
        inWorkspace: false,
        lexicalInWorkspace: inspectedRaw.lexicalInWorkspace,
        pinned: { cwd: record.cwd ?? "" },
        identityValid: false,
      };
    }
    if (!pinned) {
      return { ...this.paths.inspectCwd(record.cwd), identityValid: true };
    }
    let identityValid = true;
    try {
      verifyPinnedCwdIdentity(pinned);
    } catch {
      identityValid = false;
    }
    const inspected = this.paths.inspectCwd(pinned.cwd);
    if (!identityValid) {
      return {
        cwd: pinned.cwd,
        cwdExists: false,
        inWorkspace: false,
        lexicalInWorkspace: inspected.lexicalInWorkspace,
        pinned,
        identityValid: false,
      };
    }
    return {
      ...inspected,
      pinned,
      identityValid: true,
    };
  }
  private resolveWriteRecordCwd(record: SessionRecord): string {
    const pinned = pinnedHarnessCwd(record);
    if (!pinned) {
      return this.paths.cwd(string(record.cwd));
    }
    verifyPinnedCwdIdentity(pinned);
    if (record.cwd) {
      let currentReal: string;
      try {
        currentReal = realpathSync(record.cwd);
      } catch {
        throw new Error("session working directory diverged from pinned harness cwd");
      }
      check(
        currentReal === pinned.cwd,
        "session working directory diverged from pinned harness cwd",
      );
    }
    return this.paths.cwd(pinned.cwd);
  }
  verifyRecordWriteCwd(record: SessionRecord, expectedCwd?: string): string {
    const verified = this.resolveWriteRecordCwd(record);
    if (expectedCwd !== undefined) {
      check(verified === expectedCwd, "session working directory diverged from pinned harness cwd");
    }
    return verified;
  }
  private strictApprovalCwdMatches(rawCwd: unknown, turn: Turn): boolean {
    if (typeof rawCwd !== "string" || !rawCwd) return false;
    try {
      const pinned = pinnedHarnessCwd(turn.record) ?? turn.pinnedIdentity;
      if (pinned) {
        if (pinned.cwd !== turn.cwd) return false;
        verifyPinnedCwdIdentity(pinned);
      } else {
        verifyPinnedCwdIdentity(turn.cwd);
      }
      const resolvedRaw = realpathSync(rawCwd);
      if (resolvedRaw !== turn.cwd) return false;
      const st = lstatSync(resolvedRaw, { bigint: true });
      if (st.isSymbolicLink() || !st.isDirectory()) return false;
      if (pinned?.dev !== undefined && pinned.ino !== undefined) {
        if (st.dev.toString() !== pinned.dev || st.ino.toString() !== pinned.ino) return false;
      }
      if (pinned?.birthtimeNs !== undefined) {
        if (
          typeof st.birthtimeNs !== "bigint" ||
          st.birthtimeNs <= 0n ||
          st.birthtimeNs.toString() !== pinned.birthtimeNs
        ) {
          return false;
        }
      }
      return true;
    } catch {
      return false;
    }
  }
  private async executableRecord(id: string): Promise<SessionRecord> {
    const row = await this.observableRecord(id);
    const cwdInfo = this.inspectRecordCwd(row);
    if (cwdInfo.pinned) {
      check(cwdInfo.identityValid, "pinned session working directory unavailable");
    }
    check(
      cwdInfo.cwdExists,
      `session working directory does not exist: ${cwdInfo.cwd || row.cwd || "(empty)"}`,
    );
    check(
      cwdInfo.inWorkspace,
      `session working directory is outside configured workspaces: ${cwdInfo.cwd} (allowed roots: ${this.paths.configuredRoots().join(", ")})`,
    );
    this.resolveWriteRecordCwd(row);
    return row;
  }
  private async releasableRecord(id: string): Promise<SessionRecord> {
    const row = await this.observableRecord(id);
    const cwdInfo = this.inspectRecordCwd(row);
    check(
      cwdInfo.inWorkspace || (!cwdInfo.cwdExists && cwdInfo.lexicalInWorkspace),
      `session working directory is outside configured workspaces: ${cwdInfo.cwd || "(empty)"} (allowed roots: ${this.paths.configuredRoots().join(", ")})`,
    );
    return row;
  }
  private async ownerStatus(record: SessionRecord): Promise<OwnerStatus> {
    const turn = this.turns.get(record.id);
    if (!turn?.id) return this.inspect(record);
    const pending = this.pending(turn);
    return {
      state:
        pending?.kind === "approval"
          ? "waiting_approval"
          : pending?.kind === "question"
            ? "waiting_question"
            : "working",
      activeTurnId: turn.id,
    };
  }
  private async snapshot(record: SessionRecord): Promise<SessionStatus> {
    const { updatedAt: ownerUpdatedAt, ...owner } = await this.ownerStatus(record);
    const turn = this.turns.get(record.id);
    const last = recentTurns(record, this.directory())[0];
    const history = latestHistorySummary(record);
    const lastMs = parseIsoMs(last?.updatedAt);
    const preferredHistory = selectPreferredHistoryTurn(
      history,
      owner.activeTurnId ? { activeTurnId: owner.activeTurnId } : undefined,
    );
    const preferredHistoryMs = parseIsoMs(preferredHistory?.updatedAt);
    const preferHistoryTurn = Boolean(
      preferredHistory?.turnId &&
        (!last ||
          preferredHistory.turnId === last.turnId ||
          (preferredHistoryMs !== undefined &&
            (lastMs === undefined || preferredHistoryMs >= lastMs))),
    );
    let effectiveLastTurnId = owner.lastTurnId;
    let effectiveLastTurnStatus = owner.lastTurnStatus;
    if (!effectiveLastTurnId) {
      if (owner.activeTurnId) {
        if (preferHistoryTurn && preferredHistory?.turnId) {
          effectiveLastTurnId = preferredHistory.turnId;
          effectiveLastTurnStatus = preferredHistory.lastTurnStatus;
        } else if (last && last.turnId !== owner.activeTurnId) {
          effectiveLastTurnId = last.turnId;
          effectiveLastTurnStatus = last.lastTurnStatus;
        }
      } else if (preferHistoryTurn && preferredHistory?.turnId) {
        effectiveLastTurnId = preferredHistory.turnId;
        effectiveLastTurnStatus = preferredHistory.completed
          ? preferredHistory.lastTurnStatus
          : "interrupted";
      } else if (last) {
        effectiveLastTurnId = last.turnId;
        effectiveLastTurnStatus = last.lastTurnStatus;
      }
    }
    const lastMatchesLatest = Boolean(
      last && !owner.activeTurnId && (!effectiveLastTurnId || last.turnId === effectiveLastTurnId),
    );
    const followUp =
      !turn &&
      !record.archived &&
      record.delegation?.parent &&
      owner.state === "idle" &&
      lastMatchesLatest
        ? last?.followUps?.forms[0]
        : undefined;
    const pendingInteraction = isActive(owner.state)
      ? turn
        ? this.pending(turn)
        : delegatedInteraction(record, this.directory())
      : followUp;
    const select = turn?.id
      ? turn.selected
      : ((lastMatchesLatest ? last?.selection : undefined) ??
        record.acp_selection ??
        last?.selection ??
        {});
    const recordUpdatedAt =
      Number(record.updated_ms) > 0 ? new Date(Number(record.updated_ms)).toISOString() : undefined;
    let updatedAt: string;
    if (turn?.updatedAt) {
      updatedAt = turn.updatedAt;
    } else if (owner.activeTurnId) {
      const activeHistoryAt =
        history?.latest.turnId === owner.activeTurnId ? history.latest.updatedAt : undefined;
      updatedAt =
        maxIso(activeHistoryAt, ownerUpdatedAt, recordUpdatedAt) ?? new Date(0).toISOString();
    } else if (effectiveLastTurnId) {
      const matchingHistory =
        history?.latest.turnId === effectiveLastTurnId
          ? history.latest
          : history?.lastCompleted?.turnId === effectiveLastTurnId
            ? history.lastCompleted
            : historyTurn(record, effectiveLastTurnId, { includeIncomplete: true });
      if (matchingHistory) {
        if (matchingHistory.timestampSource === "file_mtime" && lastMatchesLatest && last) {
          updatedAt = last.updatedAt;
        } else if (lastMatchesLatest && last && matchingHistory.timestampSource === "recorded") {
          updatedAt =
            maxIso(matchingHistory.updatedAt, last.updatedAt) ?? matchingHistory.updatedAt;
        } else {
          updatedAt = matchingHistory.updatedAt;
        }
      } else if (lastMatchesLatest && last) {
        updatedAt = last.updatedAt;
      } else {
        updatedAt = maxIso(ownerUpdatedAt, recordUpdatedAt) ?? new Date(0).toISOString();
      }
    } else {
      updatedAt =
        history?.latest.updatedAt ?? ownerUpdatedAt ?? recordUpdatedAt ?? new Date(0).toISOString();
    }
    const cwdInfo = this.inspectRecordCwd(record);
    const state = {
      sessionId: record.id,
      cwd: cwdInfo.cwd,
      inWorkspace: cwdInfo.inWorkspace,
      cwdExists: cwdInfo.cwdExists,
      provider: record.provider,
      ...select,
      ...(effectiveLastTurnId
        ? {
            lastTurnId: effectiveLastTurnId,
            ...(effectiveLastTurnStatus ? { lastTurnStatus: effectiveLastTurnStatus } : {}),
          }
        : {}),
      ...owner,
      ...(followUp ? { state: "waiting_question" as const } : {}),
      ...(pendingInteraction ? { pendingInteraction } : {}),
      updatedAt,
    };
    const revision = sha256(JSON.stringify(state));
    return { ...state, revision };
  }
  async status(id: string): Promise<Json> {
    const record = await this.observableRecord(id);
    const status = await this.snapshot(record);
    const git =
      status.cwdExists && status.inWorkspace
        ? await gitWorkspace(status.cwd).catch(() => undefined)
        : undefined;
    return json({
      ...status,
      writeLock: record.delegation?.writeLock ?? false,
      ...(git ? { gitBranch: git.branch, worktree: git.path } : {}),
    });
  }

  private sessionLease(id: string): Release {
    acpSessionId(id);
    const release = tryLock(join(this.directory(), `session-${id}.lock`));
    check(release, "remote session has a submission or release in progress");
    return release;
  }

  async claimLegacy(record: SessionRecord): Promise<{ release: Release; cwd: string }> {
    const unlock = this.sessionLease(record.id);
    let releaseWork: Release | undefined;
    try {
      const cwdBefore = this.resolveWriteRecordCwd(record);
      releaseWork = await this.workLease(record, "strict");
      const cwdAfter = this.verifyRecordWriteCwd(record, cwdBefore);
      return {
        cwd: cwdAfter,
        release: () => {
          releaseWork?.();
          unlock();
        },
      };
    } catch (error) {
      releaseWork?.();
      unlock();
      throw error;
    }
  }

  private async workLease(
    record: SessionRecord,
    policy: SessionDelegation["policy"],
  ): Promise<Release> {
    const isolated = policy === "isolated_auto";
    const cwd = this.resolveWriteRecordCwd(record);
    // A delegated manual review is handled by the parent over ACP. It does
    // not depend on a user client or a notification service on this host.
    if (policy === "human_in_the_loop" && !record.delegation?.parent) {
      check(
        await (this.options.humanAvailable?.() ?? nodeAvailable()),
        "human intervention requires a reachable Kite host",
      );
    }
    if (isolated || record.delegation?.worktreeIsolated) {
      check(
        record.delegation?.worktreeIsolated && (await gitWorkspace(cwd, true))?.linked,
        "a separate linked Git worktree is required",
      );
    }
    const conflict = (other: SessionRecord, path: string, otherIsolated: boolean) =>
      ((isolated || otherIsolated) && (within(cwd, path) || within(path, cwd))) ||
      (path === cwd &&
        record.delegation?.writeLock === true &&
        other.delegation?.writeLock === true);
    for (const claim of this.workClaims.values())
      if (conflict(claim.record, claim.cwd, claim.isolated)) {
        const state = this.turns.get(claim.record.id);
        const detail = state?.id ? "active turn" : "submission in progress";
        throw new Error(
          `workspace is occupied by session ${claim.record.id || "(creating)"} (${claim.record.provider}, ${detail})`,
        );
      }
    const unlock =
      isolated || record.delegation?.writeLock
        ? tryLock(join(this.directory(), `cwd-${sha256(cwd)}.lock`))
        : () => {};
    check(unlock, "workspace write lock is held by another gateway");
    const claim = Symbol();
    this.workClaims.set(claim, { record, cwd, isolated });
    const release = () => {
      this.workClaims.delete(claim);
      unlock();
    };
    try {
      for (const row of await this.repo.list()) {
        if (row.id === record.id || !row.cwd) continue;
        let other: string;
        try {
          let otherCwd: string | undefined;
          try {
            otherCwd = pinnedHarnessCwd(row)?.cwd;
          } catch {
            otherCwd = row.cwd;
          }
          other = this.paths.cwd(otherCwd ?? row.cwd);
        } catch {
          continue;
        }
        const otherIsolated =
          row.delegation?.worktreeIsolated === true &&
          (row.delegation.policy === "isolated_auto" ||
            this.turns.get(row.id)?.policy === "isolated_auto");
        if (conflict(row, other, otherIsolated)) {
          check(isChatProvider(row.provider), "overlapping session owner cannot be verified");
          const state = await this.ownerStatus(row);
          check(
            !isActive(state.state) && !this.turns.has(row.id),
            `workspace is occupied by session ${row.id} (${row.provider}, ${state.state})`,
          );
        }
      }
      return release;
    } catch (error) {
      release();
      throw error;
    }
  }

  async spawn(provider: string, cwd: string, meta: ObjectValue): Promise<Json> {
    const defaults = sessionSelection(meta);
    const delegation =
      meta.delegation === undefined
        ? { policy: "strict" as const }
        : sessionDelegation(meta.delegation);
    check(
      !(delegation.parent && delegation.spawnedBy),
      "delegation parent and spawnedBy are mutually exclusive",
    );
    const provenance = delegation.parent ?? delegation.spawnedBy;
    check(
      !delegation.inheritedFromParent || (delegation.policy === "auto" && Boolean(provenance)),
      "inheritedFromParent requires auto policy with a verified caller",
    );
    check(
      delegation.policy !== "auto" ||
        (delegation.inheritedFromParent === true && Boolean(provenance)),
      'policy "auto" requires inheritedFromParent with a verified caller',
    );
    const title =
      delegation.label ?? (meta.title === undefined ? "" : boundedString(meta.title, 512));
    const release = await this.workLease(
      {
        id: "",
        provider: isChatProvider(provider) ? provider : this.options.defaultProvider,
        cwd,
        title,
        delegation,
      },
      delegation.policy,
    );
    let record: SessionRecord | undefined;
    let backend: AcpBackend | undefined;
    try {
      record = await this.repo.create(provider, cwd, title, delegation, defaults);
      backend = await this.connect(record);
      const selected = selectModel(
        backend,
        defaults,
        {},
        provider === "codex",
        preferredProviderSelection(provider, true),
      );
      acpTurnSettings(provider, backend.settings, delegation.policy);
      await this.repo.configure?.(record.id, selectionForDisk(selected));
      if (provider === "codex") {
        try {
          const initialTodo = renderTodoContext({ cwd, sessionId: record.id });
          if (initialTodo) {
            writeTodoContextState(
              record,
              createInitialTodoSessionState(initialTodo),
              this.options.stateDirectory,
            );
          }
        } catch {
          /* best-effort todo context baseline for Codex sessions */
        }
      }
      return {
        sessionId: record.id,
        _meta: {
          kite: {
            machine: this.options.machine,
            provider,
            threadId: backend.thread,
            state: "idle",
            ...selected,
            turboActive: delegation.policy === "auto" || delegation.policy === "isolated_auto",
            delegation: json(delegation),
          },
        },
      };
    } catch (error) {
      if (!record) throw error;
      const hadBackend = backend !== undefined;
      if (backend) {
        backend.close();
        backend = undefined;
      }
      let discarded = false;
      try {
        await this.discard(record);
        discarded = true;
      } catch {
        if (hadBackend) {
          try {
            await this.reclaim(record);
          } catch {
            // Keep a discoverable record when owner startup or teardown cannot be verified.
          }
        }
      }
      const message = error instanceof Error ? error.message : "session creation failed";
      throw new Error(discarded ? message : `${message}; remote session: ${record.id}`);
    } finally {
      backend?.close();
      release();
    }
  }

  async list(params: ObjectValue): Promise<Json> {
    const filter = optionalObject(optionalObject(params._meta).kite);
    const parentId =
      filter.parentSessionId === undefined ? undefined : boundedString(filter.parentSessionId, 128);
    const parentMachine =
      filter.parentMachine === undefined ? undefined : boundedString(filter.parentMachine, 128);
    const label = filter.label === undefined ? undefined : boundedString(filter.label, 120);
    const query =
      filter.query === undefined
        ? undefined
        : boundedString(filter.query, 200).trim().toLowerCase();
    const includeArchived =
      filter.includeArchived === undefined ? false : boolean(filter.includeArchived);
    const states = filter.states === undefined ? [] : array(filter.states).map(remoteSessionState);
    check(states.length <= 6, "too many session states");
    const rows = (await this.repo.list())
      .filter((r) => {
        if (!this.observable(r)) return false;
        if (!includeArchived && r.archived) return false;
        if (parentId && r.delegation?.parent?.sessionId !== parentId) return false;
        if (parentMachine && r.delegation?.parent?.machine !== parentMachine) return false;
        if (label && r.delegation?.label !== label) return false;
        if (query) {
          const haystack = [
            r.id,
            r.title,
            r.preview,
            r.cwd,
            r.delegation?.label,
            r.delegation?.role,
          ]
            .filter(Boolean)
            .join("\n")
            .toLowerCase();
          if (!haystack.includes(query)) return false;
        }
        return true;
      })
      .sort(
        (left, right) =>
          (Number(right.updated_ms) || 0) - (Number(left.updated_ms) || 0) ||
          right.id.localeCompare(left.id),
      );
    const cursor = optionalString(params.cursor) || "0";
    check(/^\d{1,6}$/.test(cursor) && Number(cursor) <= rows.length, "invalid session cursor");
    const start = Number(cursor),
      end = Math.min(start + 32, rows.length);
    const sessions: Json[] = [];
    for (let offset = start; offset < end; offset += 8) {
      const page = await Promise.all(
        rows.slice(offset, Math.min(offset + 8, end)).map(async (row) => {
          const cwdInfo = this.inspectRecordCwd(row);
          const [status, git] = await Promise.all([
            this.snapshot(row).catch(() => undefined),
            cwdInfo.cwdExists && cwdInfo.inWorkspace
              ? gitWorkspace(cwdInfo.cwd).catch(() => undefined)
              : Promise.resolve(undefined),
          ]);
          if (states.length && (!status || !states.includes(status.state))) return;
          const preview =
            typeof row.preview === "string" && row.preview.trim()
              ? headText(row.preview.trim(), 300)
              : undefined;
          return {
            sessionId: row.id,
            cwd: cwdInfo.cwd,
            title: row.title,
            updatedAt: status?.updatedAt ?? new Date(Number(row.updated_ms) || 0).toISOString(),
            _meta: {
              kite: {
                machine: this.options.machine,
                provider: row.provider,
                archived: row.archived === true,
                inWorkspace: cwdInfo.inWorkspace,
                cwdExists: cwdInfo.cwdExists,
                ...(preview ? { preview } : {}),
                ...(status
                  ? {
                      state: status.state,
                      activeTurnId: status.activeTurnId,
                      revision: status.revision,
                    }
                  : {}),
                ...(row.delegation
                  ? {
                      parent: json(row.delegation.parent ?? null),
                      ...(row.delegation.spawnedBy
                        ? { spawnedBy: json(row.delegation.spawnedBy) }
                        : {}),
                      label: row.delegation.label,
                      role: row.delegation.role,
                      policy: row.delegation.policy,
                      ...(row.delegation.inheritedFromParent ? { inheritedFromParent: true } : {}),
                      writeLock: row.delegation.writeLock,
                    }
                  : {}),
                ...(row.handoff ? { handoff: json(row.handoff) } : {}),
                ...(git ? { gitBranch: git.branch, worktree: git.path } : {}),
              },
            },
          };
        }),
      );
      for (const result of page) if (result) sessions.push(result);
    }
    return { sessions, ...(end < rows.length ? { nextCursor: String(end) } : {}) };
  }

  private tracksClientInteraction(turn: Turn): boolean {
    return (
      turn.policy === "human_in_the_loop" ||
      (turn.policy === "auto" && !turn.record.delegation?.parent)
    );
  }

  private updateInteraction(turn: Turn): void {
    if (this.tracksClientInteraction(turn)) {
      // A child contributes only its waiting state to session-facts.
      // Only the control plane carries forms and approval details.
      const p = this.pending(turn);
      writeDelegatedInteraction(
        turn.record,
        p && turn.record.delegation?.parent
          ? { kind: p.kind, id: tailText(p.id, 128), turnId: p.turnId }
          : p,
        this.directory(),
      );
    }
    this.changed(turn);
  }

  private async directChild(params: ObjectValue): Promise<SessionRecord> {
    const record = await this.executableRecord(acpSessionId(params.sessionId));
    const caller = sessionParent(params.parent);
    const parent = record.delegation?.parent;
    check(
      !record.archived &&
        parent &&
        parent.machine === caller.machine &&
        parent.sessionId === caller.sessionId &&
        (!parent.provider || parent.provider === caller.provider),
      "only the immediate parent can resolve a child request",
    );
    return record;
  }

  async decide(params: ObjectValue, signal: AbortSignal): Promise<Json> {
    const { id } = await this.directChild(params);
    const approvalId = boundedString(params.approvalId, 64);
    const decision = string(params.decision);
    const turn = this.turns.get(id);
    check(
      turn?.backend && turn.id && !turn.cancelRequested && turn.policy === "human_in_the_loop",
      "approval expired",
    );
    const pending = this.pending(turn);
    check(
      pending?.kind === "approval" &&
        "approvalId" in pending &&
        pending.approvalId === approvalId &&
        pending.turnId === turn.id,
      "approval expired",
    );
    check(pending.decisions.includes(decision), "decision was not offered");
    const request = [...turn.pending].find(([, p]) => p === pending);
    check(request, "approval unavailable");
    signal.throwIfAborted();
    turn.backend.write({ id: request[0], result: { decision } });
    turn.pending.delete(request[0]);
    this.updateInteraction(turn);
    return { sessionId: id, turnId: turn.id, decided: true };
  }

  async answer(params: ObjectValue, signal: AbortSignal): Promise<Json> {
    const record = await this.directChild(params);
    const { id } = record;
    const questionId = boundedString(params.questionId, 64);
    const turn = this.turns.get(id);
    if (!turn) {
      // A completed async prompt needs a new owner turn. Recheck the saved
      // question under the normal submission lease before delivery.
      const last = recentTurns(record, this.directory())[0];
      const followUps = last?.followUps;
      const form = followUps?.forms[0];
      check(last && followUps && form?.questionId === questionId, "question expired");
      const { message } = answerQuestion(form, params.answers);
      return this.submit(
        {
          sessionId: id,
          prompt: [{ type: "text", text: message }],
          ...last.selection,
          policy: followUps.policy,
        },
        signal,
        questionId,
      );
    }
    const form = this.pending(turn);
    check(
      turn.backend &&
        turn.id &&
        !turn.cancelRequested &&
        !turn.answering &&
        form?.kind === "question" &&
        "questionId" in form &&
        form.questionId === questionId,
      "question expired or not answerable",
    );
    const { rpc, message } = answerQuestion(form, params.answers);
    signal.throwIfAborted();
    turn.answering = questionId;
    try {
      const request = [...turn.pending].find(([, pending]) => pending === form);
      if (request) {
        turn.backend.write({ id: request[0], result: { answers: rpc } });
        turn.pending.delete(request[0]);
      } else {
        await turn.backend.call("turn/steer", {
          threadId: turn.backend.thread,
          expectedTurnId: turn.id,
          input: [{ type: "text", text: message }],
        });
        turn.followUps = turn.followUps.filter((f) => f !== form);
      }
      if (this.turns.get(id) === turn) this.updateInteraction(turn);
      return { sessionId: id, turnId: turn.id, answered: true };
    } finally {
      turn.answering = undefined;
    }
  }

  private interaction(turn: Turn, message: RpcMessage): void {
    const params = optionalObject(message.params);
    const id = message.id;
    if (typeof id !== "string" && typeof id !== "number") return;
    if (
      !message.method ||
      !turn.backend ||
      params.threadId !== turn.backend.thread ||
      (params.turnId !== undefined && params.turnId !== turn.id)
    )
      return;
    const approval = message.method.endsWith("requestApproval");
    const question = message.method === "item/tool/requestUserInput";
    if (question && turn.record.delegation?.parent && turn.id) {
      try {
        check(turn.pending.size < 32, "too many pending requests");
        turn.pending.set(id, parentQuestion(turn.id, String(id), params.questions));
      } catch {
        turn.backend.write({ id, error: { code: -32602, message: "Invalid delegated question" } });
        return;
      }
      this.updateInteraction(turn);
      return;
    }
    if (
      approval &&
      turn.policy === "human_in_the_loop" &&
      turn.record.delegation?.parent &&
      turn.id
    ) {
      // Never ask the parent to allow an unknown or truncated operation, and
      // never grant persistent authority as part of a one-request decision.
      const offered = params.availableDecisions;
      const decisions = ["accept", "decline"].filter(
        (d) => offered == null || (Array.isArray(offered) && offered.includes(d)),
      );
      const supported =
        message.method === "item/commandExecution/requestApproval" ||
        message.method === "item/fileChange/requestApproval";
      if (
        !supported ||
        !decisions.length ||
        turn.pending.size >= 32 ||
        Buffer.byteLength(JSON.stringify(params)) > 48 * 1024
      ) {
        turn.backend.write({ id, error: { code: -32602, message: "Invalid delegated approval" } });
        return;
      }
      const existing = turn.pending.get(id);
      if (
        existing &&
        "approvalId" in existing &&
        existing.method === message.method &&
        JSON.stringify(existing.details) === JSON.stringify(params)
      )
        return;
      turn.pending.set(id, {
        kind: "approval",
        id: String(id),
        turnId: turn.id,
        approvalId: crypto.randomUUID(),
        method: message.method,
        details: params,
        decisions,
      });
      this.updateInteraction(turn);
      return;
    }
    if (
      (turn.policy === "human_in_the_loop" && (approval || question)) ||
      (turn.policy === "auto" && !turn.record.delegation?.parent && question)
    ) {
      const pending: DelegatedInteraction = {
        kind: approval ? "approval" : "question",
        id: tailText(String(id), 128),
        turnId: turn.id,
        ...(typeof params.command === "string"
          ? { command: tailText(params.command, 16 * 1024) }
          : {}),
        ...(typeof params.cwd === "string" ? { cwd: tailText(params.cwd, 4096) } : {}),
        ...(question && Array.isArray(params.questions)
          ? {
              question: tailText(
                params.questions.map((q) => optionalString(optionalObject(q).question)).join("\n"),
                4096,
              ),
            }
          : {}),
      };
      if (turn.pending.size < 32) turn.pending.set(id, pending);
      this.updateInteraction(turn);
      return;
    }
    if (approval) {
      if (turn.policy === "auto") {
        turn.backend.write({
          id,
          result: { decision: turn.cancelRequested ? "decline" : "accept" },
        });
        return;
      }
      const toolInput =
        params.toolInput && typeof params.toolInput === "object" && !Array.isArray(params.toolInput)
          ? object(params.toolInput)
          : undefined;
      // Managed harnesses (Antigravity/Ply/DSH) attach `toolInput` plus a fallback
      // session `cwd` on `params.cwd`. Respect an explicit `toolInput.cwd` when present,
      // and fall back to `params.cwd` when the tool omits `cwd` (e.g. Antigravity run_command).
      const rawCwd =
        params.toolInput === undefined
          ? params.cwd
          : toolInput && Object.hasOwn(toolInput, "cwd")
            ? toolInput.cwd
            : toolInput
              ? params.cwd
              : undefined;
      const accepted =
        turn.policy === "strict" &&
        message.method === "item/commandExecution/requestApproval" &&
        this.strictApprovalCwdMatches(rawCwd, turn) &&
        typeof params.command === "string" &&
        turn.commands.includes(params.command) &&
        !turn.cancelRequested;
      turn.backend.write({ id, result: { decision: accepted ? "accept" : "decline" } });
    } else {
      turn.backend.write({
        id,
        error: { code: -32601, message: "Interaction requires a Kite client" },
      });
    }
  }

  private event(turn: Turn, message: RpcMessage): void {
    const params = optionalObject(message.params);
    if (
      turn.backend &&
      params.threadId !== turn.backend.thread &&
      !(message.method === "serverRequest/resolved" && params.threadId === undefined)
    )
      return;
    if (message.method === "_kite/backend_closed") {
      this.complete(turn);
      return;
    }
    if (!turn.id || !turn.backend) {
      // Coalesce consecutive agentMessage deltas so high-frequency bursts before
      // turn/start ack never overflow the buffer or drop lifecycle/interaction events.
      const isDelta = message.method === "item/agentMessage/delta" && message.id === undefined;
      if (isDelta) {
        const deltaText = optionalString(params.delta);
        const itemId =
          optionalString(params.itemId) || optionalString(optionalObject(params.item).id);
        const last = turn.early.at(-1);
        const lastParams = last ? optionalObject(last.params) : undefined;
        const lastItemId = lastParams
          ? optionalString(lastParams.itemId) || optionalString(optionalObject(lastParams.item).id)
          : "";
        if (
          last &&
          last.method === "item/agentMessage/delta" &&
          last.id === undefined &&
          lastItemId === itemId
        ) {
          const combined = optionalString(lastParams?.delta) + deltaText;
          if (Buffer.byteLength(combined, "utf8") <= 512 * 1024) {
            last.params = { ...lastParams, delta: combined };
          } else {
            turn.truncated = true;
          }
          return;
        }
        const earlyBytes = turn.early.reduce(
          (sum, entry) => sum + Buffer.byteLength(JSON.stringify(entry), "utf8"),
          0,
        );
        if (earlyBytes + Buffer.byteLength(JSON.stringify(message), "utf8") <= 512 * 1024) {
          turn.early.push(message);
        } else {
          turn.truncated = true;
        }
        return;
      }
      // Lifecycle and interaction events are never dropped from turn.early.
      turn.early.push(message);
      return;
    }
    if (message.id !== undefined) {
      this.interaction(turn, message);
      return;
    }
    if (params.turnId !== undefined && params.turnId !== turn.id) return;
    if (message.method === "turn/completed") {
      const completed = object(params.turn);
      if (completed.id === turn.id) this.complete(turn, completed);
    } else if (message.method === "serverRequest/resolved") {
      if (
        (typeof params.requestId === "string" || typeof params.requestId === "number") &&
        turn.pending.delete(params.requestId)
      )
        this.updateInteraction(turn);
    } else if (
      message.method === "item/agentMessage/delta" ||
      message.method === "item/completed" ||
      message.method === "item/started" ||
      message.method === "item/updated"
    ) {
      const item = optionalObject(params.item);
      const id = optionalString(params.itemId) || optionalString(item.id);
      if (id && turn.record.delegation?.parent && message.method !== "item/agentMessage/delta") {
        if (
          item.type === "agentMessage" &&
          item.delivery === "async" &&
          Array.isArray(item.questions)
        ) {
          try {
            const tool =
              item.providerTool === "ask_question" ? "ask_question" : "request_user_input_async";
            // A provider may send both item/started and item/completed,
            // including a late completion after the parent has replied.
            if (turn.seenForms.has(id)) return;
            const form = parentQuestion(turn.id, id, item.questions, tool);
            check(
              turn.seenForms.size < 128 &&
                turn.followUps.length < 8 &&
                Buffer.byteLength(JSON.stringify([...turn.followUps, form])) <= 64 * 1024,
              "too many async questions",
            );
            turn.seenForms.add(id);
            turn.followUps.push(form);
          } catch {
            turn.truncated = true;
            return;
          }
          this.updateInteraction(turn);
          return;
        }
        if (
          message.method === "item/completed" &&
          item.type === "commandExecution" &&
          turn.followUps.some((f) => f.id === id)
        ) {
          // Managed ask_question is also resolved by its native tool result.
          turn.followUps = turn.followUps.filter((f) => f.id !== id);
          this.updateInteraction(turn);
        }
      }
      if (id) this.project(turn, id, item, message.method, optionalString(params.delta));
    }
  }

  private project(turn: Turn, id: string, item: ObjectValue, method: string, delta: string) {
    if (method === "item/agentMessage/delta" || item.type === "agentMessage") {
      const previous = turn.messages.get(id) ?? "";
      const contentText = Array.isArray(item.content)
        ? item.content
            .map(optionalObject)
            .filter((block) => typeof block.text === "string")
            .map((block) => optionalString(block.text))
            .join("\n")
        : "";
      const incoming = optionalString(item.text) || contentText;
      const text = method === "item/agentMessage/delta" ? previous + delta : incoming || previous;
      const reply = tailText(text, ACP_READ_LIMIT);
      turn.truncated ||= text !== reply || item.truncated === true;
      turn.messages.set(id, reply);
      let size = 0;
      for (const [key, value] of [...turn.messages].reverse()) {
        size += Buffer.byteLength(value);
        if (size > 2 * ACP_READ_LIMIT || turn.messages.size > 64) {
          turn.messages.delete(key);
          turn.truncated = true;
        }
      }
    } else if (
      [
        "commandExecution",
        "fileChange",
        "mcpToolCall",
        "dynamicToolCall",
        "customToolCall",
        "webSearch",
        "imageView",
        "imageGeneration",
        "collabAgentToolCall",
      ].includes(optionalString(item.type))
    ) {
      const previous = turn.tools.get(id);
      const output = optionalString(item.aggregatedOutput) || optionalString(item.output);
      const retained = tailText(output, 32 * 1024);
      const rawCommand =
        optionalString(item.command) ||
        optionalString(previous?.command) ||
        optionalString(item.title) ||
        optionalString(item.name);
      const retainedId = tailText(id, 128);
      const retainedCommand = tailText(rawCommand, 2048);
      turn.truncated ||=
        retained !== output ||
        retainedId !== id ||
        retainedCommand !== rawCommand ||
        optionalObject(item._meta).outputTruncated === true;
      turn.tools.set(id, {
        id: retainedId,
        type: item.type,
        command: retainedCommand,
        status:
          item.status === "declined"
            ? "declined"
            : item.status === "failed" ||
                item.failed === true ||
                (typeof item.exitCode === "number" && item.exitCode !== 0)
              ? "failed"
              : method === "item/started" || method === "item/updated"
                ? "in_progress"
                : "completed",
        ...(typeof item.exitCode === "number" ? { exitCode: item.exitCode } : {}),
        output: retained,
      });
      if (turn.tools.size > 24) {
        const oldest = turn.tools.keys().next().value;
        if (oldest) turn.tools.delete(oldest);
        turn.truncated = true;
      }
    }
  }

  private complete(turn: Turn, completed?: ObjectValue): void {
    if (this.turns.get(turn.record.id) !== turn) return;
    let result: TurnResult | undefined;
    try {
      if (completed && turn.id) {
        const status = string(completed.status);
        // Completion may precede the steer acknowledgement. Never offer
        // an in-flight answer for replay against a subsequent turn.
        const open = turn.followUps.filter((f) => f.questionId !== turn.answering);
        const completedAtMs = Date.now();
        result = {
          turnId: turn.id,
          ...(turn.userText ? { user: turn.userText } : {}),
          reply: [...turn.messages.values()].join(""),
          tools: [...turn.tools.values()],
          stopReason: stopReason(status),
          lastTurnStatus: status,
          updatedAt: new Date(completedAtMs).toISOString(),
          timestampSource: "recorded",
          truncated: turn.truncated,
          selection: selectionForDisk(turn.selected),
          ...(status === "completed" && open.length
            ? { followUps: { policy: turn.policy, forms: open } }
            : {}),
        };
        saveTurn(turn.record, result, this.options.stateDirectory);
        if (!this.options.repository) {
          const replyTrimmed = result.reply.trim();
          const replyPreview = replyTrimmed ? [...replyTrimmed].slice(0, 120).join("") : undefined;
          this.queueCatalogNote(
            turn.record.id,
            {
              ...(replyPreview ? { preview: replyPreview } : {}),
              activity: true,
            },
            completedAtMs,
          );
        }
      }
    } catch {
      // The owner history remains available even when the projection cannot be written.
      result = undefined;
    } finally {
      this.turns.delete(turn.record.id);
      turn.backend?.close();
      try {
        if (this.tracksClientInteraction(turn))
          writeDelegatedInteraction(turn.record, undefined, this.directory());
      } finally {
        turn.unlock();
        turn.done.resolve(result);
        this.changed();
      }
    }
  }

  async submit(params: ObjectValue, signal: AbortSignal, answering?: string): Promise<Json> {
    const id = acpSessionId(params.sessionId);
    const requested = sessionSelection(params);
    const input = this.paths.prompt(params.prompt);
    const commands = acpCommands(params.allowCommands);
    const waitMs = acpLimit(params.waitMs, 0, 30_000);
    check(this.turns.size < MAX_ACTIVE_TURNS, "gateway active session limit reached");
    const unlock = this.sessionLease(id);
    let work: Release | undefined;
    const releaseWork = () => {
      work?.();
      work = undefined;
    };
    let turn: Turn | undefined;
    let handedOff = false;
    try {
      const record = await this.executableRecord(id);
      check(!record.archived, "remote session is archived");
      const basePolicy = record.delegation?.policy ?? "strict";
      const policy = params.policy === undefined ? basePolicy : delegationPolicy(params.policy);
      check(
        basePolicy !== "strict" || (policy !== "auto" && policy !== "isolated_auto"),
        "strict delegated session cannot escalate to automatic permission policy",
      );
      check(
        policy !== "auto" || basePolicy === "auto" || basePolicy === "isolated_auto",
        'session cannot escalate to "auto" policy from a non-automatic delegation',
      );
      const cwd = this.resolveWriteRecordCwd(record);
      work = await this.workLease(record, policy);
      this.verifyRecordWriteCwd(record, cwd);
      await verifyRevision(cwd, params.expectedRevision);
      const status = await this.ownerStatus(record);
      check(!isActive(status.state), "remote session already has an active turn");
      let followUps: ParentQuestion[] = [];
      if (answering) {
        const last = recentTurns(record, this.directory())[0];
        check(
          status.state === "idle" &&
            last?.followUps?.forms[0]?.questionId === answering &&
            (!status.lastTurnId || status.lastTurnId === last.turnId),
          "question expired",
        );
        followUps = last.followUps.forms.slice(1);
      }
      check(this.turns.size < MAX_ACTIVE_TURNS, "gateway active session limit reached");
      const rawUserText = input
        .map((block) => optionalString(block.text))
        .filter(Boolean)
        .join("\n")
        .trim();
      const userText = headText(rawUserText, 16 * 1024);
      const pinnedIdentity = pinnedHarnessCwd(record) ?? capturePinnedCwdIdentity(cwd);
      const current: Turn = {
        record,
        cwd,
        ...(pinnedIdentity ? { pinnedIdentity } : {}),
        policy,
        commands,
        userText,
        cancelRequested: false,
        updatedAt: now(),
        selected: { model: "", effort: "" },
        done: Promise.withResolvers(),
        unlock: () => {
          releaseWork();
          unlock();
        },
        pending: new Map(),
        followUps,
        seenForms: new Set(followUps.map((form) => form.id)),
        messages: new Map(),
        tools: new Map(),
        truncated: userText !== rawUserText,
        early: [],
      };
      turn = current;
      this.turns.set(id, turn);
      const backend = await this.connect(
        record,
        (message) => this.event(current, message),
        (message) => this.event(current, message),
      );
      if (this.turns.get(id) !== current) {
        backend.close();
        throw new Error("owner disconnected during attachment");
      }
      current.backend = backend;
      check(backend.status !== "active", "remote session already has an active turn");
      current.selected = selectModel(
        backend,
        record.acp_selection ?? {},
        requested,
        record.provider === "codex",
      );
      check(!signal.aborted, "connection closed before submitting");
      check(!current.cancelRequested, "submission cancelled before delivery");
      // Re-verify catalog delegation policy right before dispatch so a human UI
      // downgrade completed while connecting cannot be bypassed by a stale policy.
      const freshRecord = await this.executableRecord(id);
      check(!signal.aborted, "connection closed before submitting");
      check(!current.cancelRequested, "submission cancelled before delivery");
      check(!freshRecord.archived, "remote session is archived");
      const freshBasePolicy = freshRecord.delegation?.policy ?? "strict";
      const freshPolicy =
        params.policy === undefined ? freshBasePolicy : delegationPolicy(params.policy);
      check(
        freshBasePolicy !== "strict" || (freshPolicy !== "auto" && freshPolicy !== "isolated_auto"),
        "strict delegated session cannot escalate to automatic permission policy",
      );
      check(
        freshPolicy !== "auto" || freshBasePolicy === "auto" || freshBasePolicy === "isolated_auto",
        'session cannot escalate to "auto" policy from a non-automatic delegation',
      );
      check(freshPolicy === policy, "session delegation policy changed before submission; retry");
      current.record = freshRecord;
      this.verifyRecordWriteCwd(freshRecord, cwd);
      const settings = acpTurnSettings(freshRecord.provider, backend.settings, policy);
      const codexApprovalPolicy =
        freshRecord.provider === "codex" ? (policy === "auto" ? "never" : "on-request") : undefined;
      const todoRefresh =
        freshRecord.provider === "codex"
          ? renderTodoRefreshBlock(
              { cwd, sessionId: freshRecord.id, userIntent: userText },
              readTodoContextState(freshRecord, this.options.stateDirectory),
              false,
            )
          : null;
      if (freshRecord.provider === "codex" && todoRefresh?.block) {
        // Inject refreshed todo context strictly via Codex's developerInstructions
        // channel on thread/resume so turn/start.input stays pure user text and
        // never pollutes visible rollout history, handoff, or Auto-Dream harvests.
        await backend.call("thread/resume", {
          threadId: backend.thread,
          excludeTurns: true,
          developerInstructions: kiteSystemPrompt({
            cwd,
            sessionId: freshRecord.id,
            userIntent: userText,
            todoBlockOverride: todoRefresh.block,
          }),
        });
      }
      // Serialize against the actual owner, including clients outside the gateway.
      const ack = object(
        object(
          await backend.call("turn/start", {
            threadId: backend.thread,
            input,
            ...current.selected,
            ...(freshRecord.provider === "codex"
              ? {}
              : { _kiteRequireIdle: true, _kiteDelegationPolicy: policy }),
            ...(settings ? { sessionSettings: settings } : {}),
            ...(codexApprovalPolicy ? { approvalPolicy: codexApprovalPolicy } : {}),
          }),
        ).turn,
      );
      if (todoRefresh) {
        try {
          writeTodoContextState(freshRecord, todoRefresh.nextState, this.options.stateDirectory);
        } catch {
          /* best-effort persistence after turn acknowledgement */
        }
      }
      current.id = boundedString(ack.id, 128);
      check(
        this.turns.get(id) === current,
        "owner disconnected before acknowledgement; inspect the remote session",
      );
      handedOff = true;
      if (!this.options.repository) {
        const preview = userText ? [...userText].slice(0, 120).join("") : undefined;
        const submittedAtMs = Date.now();
        this.queueCatalogNote(
          id,
          {
            ...(preview ? { preview } : {}),
            ...(userText ? { title: cleanProvisionalTitle(userText) } : {}),
            activity: true,
          },
          submittedAtMs,
        );
      }
      for (const message of current.early.splice(0)) {
        if (this.turns.get(id) !== current) break;
        this.event(current, message);
      }
      if (
        this.turns.get(id) === current &&
        ["completed", "interrupted", "failed"].includes(optionalString(ack.status))
      )
        this.complete(current, ack);
      this.changed(current);
      const turnId = current.id;
      if (current.cancelRequested && this.turns.get(id) === current) {
        await backend.call("turn/interrupt", { threadId: backend.thread, turnId });
      }
      const result = waitMs ? await this.awaitResult(current, waitMs, signal) : undefined;
      if (result)
        return {
          ...boundedTurn(id, result, ACP_READ_DEFAULT, false),
          state: result.followUps ? "waiting_question" : terminalState(result.lastTurnStatus),
          ...(result.followUps ? { pendingInteraction: result.followUps.forms[0] } : {}),
          completed: true,
        };
      const pendingInteraction = this.pending(current);
      return {
        sessionId: id,
        turnId,
        ...(pendingInteraction ? { pendingInteraction: json(pendingInteraction) } : {}),
        state:
          pendingInteraction?.kind === "approval"
            ? "waiting_approval"
            : pendingInteraction?.kind === "question"
              ? "waiting_question"
              : "working",
      };
    } finally {
      if (!handedOff) {
        if (turn && this.turns.get(id) === turn) this.complete(turn);
        else if (!turn) {
          releaseWork();
          unlock();
        }
      }
    }
  }

  private async awaitResult(turn: Turn, timeout: number, signal: AbortSignal) {
    if (this.pending(turn)) return;
    const timeoutResult = Promise.withResolvers<undefined>();
    const abort = () => timeoutResult.resolve(undefined);
    const timer = setTimeout(abort, timeout);
    const onInteraction = () => {
      if (this.pending(turn)) abort();
    };
    this.waiters.add(onInteraction);
    signal.addEventListener("abort", abort, { once: true });
    if (signal.aborted) abort();
    try {
      return await Promise.race([turn.done.promise, timeoutResult.promise]);
    } finally {
      clearTimeout(timer);
      this.waiters.delete(onInteraction);
      signal.removeEventListener("abort", abort);
    }
  }

  private liveTurnSnapshot(turn: Turn): TurnResult | undefined {
    if (!turn.id) return undefined;
    return {
      turnId: turn.id,
      ...(turn.userText ? { user: turn.userText } : {}),
      reply: [...turn.messages.values()].join(""),
      tools: [...turn.tools.values()],
      stopReason: "in_progress",
      lastTurnStatus: "in_progress",
      completed: false,
      truncated: turn.truncated,
      updatedAt: turn.updatedAt,
      timestampSource: "recorded",
    };
  }

  async read(params: ObjectValue): Promise<Json> {
    const record = await this.observableRecord(acpSessionId(params.sessionId));
    const turnId = params.turnId === undefined ? undefined : boundedString(params.turnId, 128);
    const recentCount =
      params.recentTurns === undefined
        ? undefined
        : acpLimit(params.recentTurns, 0, ACP_READ_MAX_RECENT_TURNS, 1);
    check(!(turnId && recentCount !== undefined), "turnId and recentTurns cannot be combined");
    const max = acpLimit(params.maxBytes, ACP_READ_DEFAULT, ACP_READ_LIMIT, 1);
    const includeTools =
      params.includeToolSummaries === undefined ? true : boolean(params.includeToolSummaries);
    const turns = recentTurns(record, this.directory());
    const liveTurn = this.turns.get(record.id);

    if (recentCount !== undefined) {
      const status = await this.snapshot(record);
      const incompleteStatus = status.activeTurnId
        ? "in_progress"
        : status.lastTurnStatus === "failed" || status.state === "failed"
          ? "failed"
          : "interrupted";
      const fromHistory = historyAllTurns(record, {
        includeIncomplete: true,
        incompleteStatus,
      });
      const merged: ConversationTurn[] = [...fromHistory];
      const indexByTurnId = new Map<string, number>();
      const rebuildIndex = () => {
        indexByTurnId.clear();
        for (let i = 0; i < merged.length; i++) {
          const tid = merged[i]?.turnId;
          if (tid) indexByTurnId.set(tid, i);
        }
      };
      rebuildIndex();
      for (const saved of [...turns].reverse()) {
        const entry: ConversationTurn = {
          turnId: saved.turnId,
          ...(saved.user ? { user: saved.user } : {}),
          reply: saved.reply,
          tools: saved.tools,
          stopReason: saved.stopReason,
          lastTurnStatus: saved.lastTurnStatus,
          completed: saved.completed ?? true,
          truncated: saved.truncated,
          updatedAt: saved.updatedAt,
          timestampSource: saved.timestampSource ?? "recorded",
        };
        const existingIndex = indexByTurnId.get(saved.turnId);
        if (existingIndex === undefined) {
          insertTurnChronologically(merged, entry);
          rebuildIndex();
        } else {
          const existing = merged[existingIndex];
          if (existing && !existing.reply && entry.reply) {
            merged[existingIndex] = {
              ...entry,
              ...(existing.user && !entry.user ? { user: existing.user } : {}),
            };
          } else if (
            existing &&
            existing.timestampSource === "file_mtime" &&
            entry.timestampSource === "recorded"
          ) {
            merged[existingIndex] = {
              ...existing,
              updatedAt: entry.updatedAt,
              timestampSource: "recorded",
            };
          }
        }
      }
      const liveSnapshot = liveTurn ? this.liveTurnSnapshot(liveTurn) : undefined;
      if (liveSnapshot) {
        const liveEntry: ConversationTurn = {
          turnId: liveSnapshot.turnId,
          ...(liveSnapshot.user ? { user: liveSnapshot.user } : {}),
          reply: liveSnapshot.reply,
          tools: liveSnapshot.tools,
          stopReason: liveSnapshot.stopReason,
          lastTurnStatus: liveSnapshot.lastTurnStatus,
          completed: false,
          truncated: liveSnapshot.truncated,
          updatedAt: liveSnapshot.updatedAt,
          timestampSource: liveSnapshot.timestampSource ?? "recorded",
        };
        const existingIndex = indexByTurnId.get(liveSnapshot.turnId);
        if (existingIndex === undefined) merged.push(liveEntry);
        else merged[existingIndex] = liveEntry;
      }
      const selected = merged.slice(-recentCount);
      const latest = selected.at(-1);
      const topUpdatedAt = status.activeTurnId
        ? status.updatedAt
        : latest
          ? latest.updatedAt
          : status.updatedAt;
      return boundedRecentTurns(
        {
          sessionId: record.id,
          title: record.title,
          cwd: status.cwd,
          inWorkspace: status.inWorkspace,
          cwdExists: status.cwdExists,
          state: status.state,
          completed: !status.activeTurnId && (latest?.completed ?? true),
          ...(latest?.turnId
            ? { turnId: latest.turnId }
            : status.activeTurnId
              ? { turnId: status.activeTurnId }
              : {}),
          ...(latest
            ? { stopReason: latest.stopReason, lastTurnStatus: latest.lastTurnStatus }
            : {}),
          updatedAt: topUpdatedAt,
        },
        selected,
        max,
        includeTools,
      );
    }

    if (turnId) {
      const saved = turns.find((result) => result.turnId === turnId);
      if (saved) return boundedTurn(record.id, saved, max, includeTools);
      const liveSnapshot = liveTurn?.id === turnId ? this.liveTurnSnapshot(liveTurn) : undefined;
      const status = await this.snapshot(record);
      if (liveSnapshot) {
        return boundedTurn(record.id, liveSnapshot, max, includeTools, {
          state: status.state,
          completed: false,
        });
      }
      const incompleteStatus =
        status.activeTurnId === turnId
          ? "in_progress"
          : status.lastTurnStatus === "failed" || status.state === "failed"
            ? "failed"
            : "interrupted";
      const fromHistory = historyTurn(record, turnId, {
        includeIncomplete: true,
        incompleteStatus,
      });
      if (fromHistory) {
        return boundedTurn(
          record.id,
          fromHistory,
          max,
          includeTools,
          fromHistory.completed === false || status.activeTurnId === turnId
            ? { state: status.state, completed: false }
            : undefined,
        );
      }
      check(status.activeTurnId === turnId, "turn result is unavailable");
      return {
        sessionId: record.id,
        turnId: status.activeTurnId,
        state: status.state,
        completed: false,
      };
    }

    const status = await this.snapshot(record);
    if (status.activeTurnId) {
      const liveSnapshot =
        liveTurn?.id === status.activeTurnId ? this.liveTurnSnapshot(liveTurn) : undefined;
      if (liveSnapshot) {
        return boundedTurn(record.id, liveSnapshot, max, includeTools, {
          state: status.state,
          completed: false,
        });
      }
      const inFlight = historyTurn(record, status.activeTurnId, {
        includeIncomplete: true,
        incompleteStatus: "in_progress",
      });
      if (inFlight) {
        return boundedTurn(record.id, inFlight, max, includeTools, {
          state: status.state,
          completed: false,
        });
      }
      return {
        sessionId: record.id,
        turnId: status.activeTurnId,
        state: status.state,
        completed: false,
      };
    }

    const incompleteStatus =
      status.lastTurnStatus === "failed" || status.state === "failed" ? "failed" : "interrupted";
    const saved =
      turns.find((result) => result.turnId === status.lastTurnId) ??
      historyTurn(record, status.lastTurnId, {
        includeIncomplete: true,
        incompleteStatus,
      }) ??
      turns[0];
    if (saved) {
      return boundedTurn(
        record.id,
        saved,
        max,
        includeTools,
        saved.completed === false ? { state: status.state, completed: false } : undefined,
      );
    }
    return {
      sessionId: record.id,
      ...(status.lastTurnId ? { turnId: status.lastTurnId } : {}),
      state: status.state,
      completed: false,
    };
  }

  async wait(params: ObjectValue, signal: AbortSignal): Promise<Json> {
    const ids = array(params.sessionIds).map(acpSessionId);
    check(
      ids.length > 0 && ids.length <= ACP_MAX_WAIT_SESSIONS && new Set(ids).size === ids.length,
      "invalid wait session list",
    );
    const since = params.since === undefined ? {} : object(params.since);
    for (const [id, revision] of Object.entries(since)) {
      check(ids.includes(id), "unknown wait session revision");
      boundedString(revision, 128);
    }
    const deadline = Date.now() + acpLimit(params.timeoutMs, 60_000, 60_000);
    while (!signal.aborted) {
      const changed = Promise.withResolvers<void>();
      const wake = () => changed.resolve();
      this.waiters.add(wake);
      signal.addEventListener("abort", wake, { once: true });
      let timer: ReturnType<typeof setTimeout> | undefined;
      try {
        const records = await this.repo.list();
        const sessions = await Promise.all(
          ids.map((id) => {
            const record = records.find((row) => row.id === id);
            check(record, "wait session not found");
            check(
              this.observable(record),
              `wait session provider "${record.provider}" is not supported by ACP`,
            );
            return this.snapshot(record);
          }),
        );
        const ready = sessions.find(
          (session) => session.state !== "working" && since[session.sessionId] !== session.revision,
        );
        if (ready) return json({ timedOut: false, sessionId: ready.sessionId, sessions });
        const remaining = deadline - Date.now();
        if (remaining <= 0) return json({ timedOut: true, sessions });
        timer = setTimeout(wake, Math.min(750, remaining));
        await changed.promise;
      } finally {
        clearTimeout(timer);
        this.waiters.delete(wake);
        signal.removeEventListener("abort", wake);
      }
    }
    throw new Error("connection closed while waiting");
  }

  async cancel(id: string): Promise<Json> {
    const record = await this.releasableRecord(id);
    const turn = this.turns.get(id);
    if (turn && !turn.id) {
      turn.cancelRequested = true;
      return { sessionId: id, cancellationRequested: true };
    }
    const status = await this.ownerStatus(record);
    if (!isActive(status.state)) return json(await this.snapshot(record));
    const turnId = status.activeTurnId;
    check(turnId, "active turn identity unavailable");
    try {
      const backend = turn?.backend;
      if (turn) turn.cancelRequested = true;
      if (backend) await backend.call("turn/interrupt", { threadId: backend.thread, turnId });
      else if (this.options.interrupt) await this.options.interrupt(record, turnId);
      else {
        check(record.pane_id && record.reference, "active owner identity unavailable");
        await backendRpc(record.pane_id, "turn/interrupt", {
          threadId: record.reference.value,
          turnId,
        });
      }
    } catch (error) {
      if ((await this.ownerStatus(record)).activeTurnId === turnId) throw error;
    }
    return json(await this.snapshot(record));
  }

  private reclaim(record: SessionRecord) {
    return (
      this.options.release?.(record) ?? releaseRemoteSession(record.id, this.options.terminalPath)
    );
  }

  private async discard(record: SessionRecord): Promise<void> {
    if (this.options.discard) {
      await this.options.discard(record);
      return;
    }
    if (this.options.repository || this.options.release) {
      if (this.options.release) await this.options.release(record);
      check(this.repo.remove, "repository cannot discard failed session");
      await this.repo.remove(record.id);
      return;
    }
    await sessionDelete(record.id, this.options.terminalPath);
  }

  async release(params: ObjectValue): Promise<Json> {
    const id = acpSessionId(params.sessionId);
    const force = params.forceCancel === undefined ? false : boolean(params.forceCancel);
    let record = await this.releasableRecord(id);
    const current = await this.snapshot(record);
    if (current.state === "released") return json({ ...current, released: true });
    const followUp = current.state === "waiting_question" && !current.activeTurnId;
    if (followUp && !force) {
      return json({ ...current, released: false, reason: "pending_question" });
    }
    if ((!followUp && isActive(current.state)) || this.turns.has(id)) {
      if (!force) return json({ ...current, released: false, reason: "active_turn" });
      let status: OwnerStatus;
      await this.cancel(id);
      const deadline = Date.now() + 10_000;
      do {
        if (Date.now() >= deadline)
          return {
            ...object(json(await this.snapshot(record))),
            released: false,
            reason: "cancellation_pending",
          };
        await sleep(100);
        record = await this.releasableRecord(id);
        status = await this.ownerStatus(record);
      } while (isActive(status.state) || this.turns.has(id));
    }
    const unlock = this.sessionLease(id);
    try {
      await this.reclaim(await this.releasableRecord(id));
      return json({ ...(await this.snapshot(await this.releasableRecord(id))), released: true });
    } finally {
      unlock();
    }
  }
}
