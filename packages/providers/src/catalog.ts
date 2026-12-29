import { existsSync, lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";
import {
  type Catalog,
  catalog,
  catalogEnvelope,
  check,
  isChatProvider,
  isManagedProvider,
  type ObjectValue,
  object,
  SESSION_ID,
  type SessionRecord,
  session,
  string,
  UUID,
} from "@kite/protocol";
import {
  atomic,
  atomicBytes,
  home,
  locked,
  privateDir,
  readJson,
  type StagedAtomicFile,
  same,
  sha256,
  stageAtomicBytes,
} from "@kite/runtime";
import { codexThread, setCodexArchived } from "./codex-storage";
import {
  isRuntimeBackend,
  isValidOwnerHandle,
  normalizeRuntimeAttachment,
} from "./terminal-backend";
export const catalogRoot = () => privateDir(join(home(), ".local/share/kite"));
export const stateDir = () => privateDir(join(home(), ".local/state/kite/codex"));
export const registryKey = (handle: string) => sha256(handle).slice(0, 20);
// Stable digest of catalog contents excluding the volatile `now_ms` clock.
export function catalogStamp(current: Catalog): string {
  const { version, revision, sessions } = current;
  return sha256(JSON.stringify({ version, revision, sessions }).slice(0, -1));
}

function unsupportedOwner(record: SessionRecord): boolean {
  return (
    !isManagedProvider(record.provider) && !!record.pane_id && !isValidOwnerHandle(record.pane_id)
  );
}

function savedSession(row: ObjectValue): SessionRecord {
  const record = session(row);
  if (record.runtime != null && !isRuntimeBackend(string(object(record.runtime).backend))) {
    delete record.runtime;
  }
  if (!unsupportedOwner(record)) return record;
  delete record.runtime;
  // Keep the native thread and its metadata. An unresolved registration must
  // still fence reopening and deletion, even though we cannot address its owner.
  const pane = record.pane_id;
  if (
    record.provider === "codex" &&
    pane &&
    lstatSync(join(stateDir(), `${registryKey(pane)}.json`), { throwIfNoEntry: false })
  )
    return record;
  record.pane_id = record.terminal_id = record.workspace_id = record.agent_name = "";
  return record;
}

function deletionMarkers(record: SessionRecord, includeOriginal = false): string[] {
  check(SESSION_ID.test(record.id), "invalid session ID");
  const names = [`id-${record.id}`];
  if (record.reference) {
    const { source, agent, kind, value } = record.reference;
    const referenceMarker = (origin: string) =>
      `ref-${sha256(JSON.stringify([origin, agent, kind, value]))}`;
    names.push(referenceMarker(source));
    if ((agent === "codex" || agent === "claude") && kind === "id") {
      names.push(`cref-${sha256(JSON.stringify([agent, kind, value]))}`);
      // The original catalog recorded only the source-specific marker.
      if (includeOriginal && source === `kite:${agent}`)
        names.push(referenceMarker(`herdr:${agent}`));
    }
  }
  const directory = join(catalogRoot(), "deleted-sessions");
  return names.map((name) => join(directory, name));
}
/** Markers contain no conversation content and fence stale discovery from every client. */
export const sessionDeleted = (record: SessionRecord) =>
  deletionMarkers(record, true).some(existsSync);
export function markSessionDeleted(record: SessionRecord): void {
  privateDir(join(catalogRoot(), "deleted-sessions"));
  // The reference marker goes first: interrupted writes must also fence rediscovery under a new ID.
  for (const path of deletionMarkers(record).reverse()) atomic(path, {});
}
function diskCatalog() {
  const file = join(catalogRoot(), "sessions.json");
  const value = existsSync(file)
    ? catalogEnvelope(readJson(file))
    : { version: 1 as const, revision: 0, sessions: [] };
  const sessions: SessionRecord[] = [];
  const foreign: ObjectValue[] = [];
  const ids = new Set<string>();
  for (const entry of value.sessions) {
    const row = object(entry);
    check(
      typeof row.id === "string" && SESSION_ID.test(row.id) && !ids.has(row.id),
      "invalid or duplicate session ID",
    );
    ids.add(row.id);
    if (row.provider === "claude" || isChatProvider(row.provider)) sessions.push(savedSession(row));
    else {
      check(
        typeof row.provider === "string" && /^[a-z][a-z0-9_-]{0,63}$/.test(row.provider),
        "invalid provider",
      );
      foreign.push(row);
    }
  }
  return { version: value.version, revision: value.revision, sessions, foreign };
}
function prepareCatalogDisk(value: Catalog): { next: Catalog; bytes: Buffer } {
  const next = {
    ...value,
    revision: value.revision + 1,
    now_ms: Date.now(),
    sessions: value.sessions.filter((record) => !sessionDeleted(record)),
  };
  // Preserve future provider rows as opaque JSON, even across native CAS writes.
  const { foreign } = diskCatalog();
  const reserved = new Set(foreign.map((row) => row.id));
  check(next.sessions.length + foreign.length <= 1024, "session catalog is full");
  for (const record of next.sessions) {
    check(!reserved.has(record.id), "duplicate or reserved session ID");
    reserved.add(record.id);
  }
  const disk = { ...next, sessions: [...next.sessions, ...foreign] };
  const bytes = Buffer.from(JSON.stringify(disk));
  check(bytes.byteLength <= 1024 * 1024, "session catalog is full");
  return { next, bytes };
}
export function saveCatalogUnlocked(value: Catalog): Catalog {
  const { next, bytes } = prepareCatalogDisk(value);
  atomicBytes(join(catalogRoot(), "sessions.json"), bytes);
  return next;
}
export function catalogUnlocked(): Catalog {
  const { revision, sessions } = diskCatalog();
  return {
    version: 1,
    revision,
    sessions: sessions.filter((record) => !sessionDeleted(record)),
    now_ms: Date.now(),
  };
}
export const catalogRead = () => locked(join(catalogRoot(), "sessions.lock"), catalogUnlocked);
export const sessionLock = (id: string) => {
  check(SESSION_ID.test(id), "invalid session ID");
  return join(catalogRoot(), `session-${id}.lock`);
};
export async function catalogWrite(value: unknown): Promise<Catalog | { conflict: true }> {
  // The Rust Catalog wire DTO omits the on-disk schema version.
  const request = object(value);
  const incoming = catalog({ version: 1, ...request });
  return locked(join(catalogRoot(), "sessions.lock"), async () => {
    const current = catalogUnlocked();
    if (current.revision !== incoming.revision) return { conflict: true };
    const previousById = new Map(current.sessions.map((record) => [record.id, record]));
    for (const record of incoming.sessions) {
      const previous = previousById.get(record.id);
      // Lineage and remote defaults are assigned by the gateway, not by a
      // client updating history, display metadata, or archive state.
      if (previous?.delegation) record.delegation = previous.delegation;
      else delete record.delegation;
      if (previous?.acp_selection) record.acp_selection = previous.acp_selection;
      else delete record.acp_selection;
      if (previous?.handoff) record.handoff = previous.handoff;
      else if (record.handoff === undefined) delete record.handoff;
      // A persisted, unaddressable owner still fences changes until that registration is released.
      if (unsupportedOwner(record) || (previous && unsupportedOwner(previous))) {
        check(
          previous &&
            record.provider === previous.provider &&
            same(record.reference, previous.reference) &&
            (["pane_id", "terminal_id", "workspace_id", "agent_name"] as const).every(
              (field) => record[field] === previous[field],
            ),
          "unsupported session attachment",
        );
      }
      const runtime = normalizeRuntimeAttachment(record.runtime);
      if (runtime) record.runtime = runtime;
      else delete record.runtime;
    }
    const archived = new Map(current.sessions.filter((r) => r.archived).map((r) => [r.id, r]));
    for (const record of incoming.sessions) {
      const previous = archived.get(record.id),
        thread = codexThread(record);
      if (!record.archived && previous && thread && thread === codexThread(previous))
        await setCodexArchived(thread, false);
    }
    return saveCatalogUnlocked(incoming);
  });
}
export async function noteSession(id: string, input: unknown) {
  const fields = object(input);
  const preview = string(fields.preview);
  const title = fields.title == null ? undefined : string(fields.title);
  check(
    SESSION_ID.test(id) && [...preview].length <= 120 && (!title || [...title].length <= 48),
    "invalid session preview",
  );
  return locked(join(catalogRoot(), "sessions.lock"), () => {
    const catalog = catalogUnlocked();
    const record = catalog.sessions.find((r) => r.id === id);
    if (!record) return null;
    // The first prompt is a provisional label. Further sends update only the
    // preview, including when the model's title arrived before this receipt.
    const provisional = !record.title && record.automatic_title === true && title;
    if (record.preview === preview && !provisional) return { record, revision: catalog.revision };
    if (record.preview !== preview) {
      record.preview = preview;
      record.updated_ms = Date.now();
    }
    if (provisional) record.title = provisional;
    return { record, revision: saveCatalogUnlocked(catalog).revision };
  });
}

export function normalizedSessionTitle(value: unknown): string | undefined {
  if (typeof value !== "string") return;
  const title = value.trim();
  return /^[^\p{Cc}\p{Zl}\p{Zp}]{1,48}$/u.test(title) ? title : undefined;
}

/** A title is local catalog metadata. A late suggestion must never change a
 * named, archived, deleted or rebound session, or reorder it by activity. */
export async function acceptSessionTitle(
  id: string,
  reference: NonNullable<SessionRecord["reference"]>,
  suggestion: string,
): Promise<boolean> {
  const title = normalizedSessionTitle(suggestion);
  if (!title) return false;
  return locked(join(catalogRoot(), "sessions.lock"), () => {
    const catalog = catalogUnlocked();
    const record = catalog.sessions.find((row) => row.id === id);
    if (
      !record ||
      record.archived ||
      record.automatic_title !== true ||
      !same(record.reference, reference)
    )
      return false;
    record.title = title;
    record.automatic_title = false;
    saveCatalogUnlocked(catalog);
    return true;
  });
}
export async function patchSessionWithRevision(
  id: string,
  fields: Partial<SessionRecord>,
): Promise<{ record: SessionRecord; revision: number }> {
  return locked(join(catalogRoot(), "sessions.lock"), () => {
    const value = catalogUnlocked();
    const record = value.sessions.find((r) => r.id === id);
    check(record, "session not found");
    Object.assign(record, fields);
    const saved = saveCatalogUnlocked(value);
    return { record, revision: saved.revision };
  });
}
export async function patchSession(
  id: string,
  fields: Partial<SessionRecord>,
): Promise<SessionRecord> {
  return (await patchSessionWithRevision(id, fields)).record;
}
function applyStandaloneHumanTurnPolicy(record: SessionRecord, manualPermission: boolean): boolean {
  const delegation = record.delegation;
  if (!delegation || delegation.parent) return false;
  if (delegation.policy === "strict") {
    delegation.policy = "human_in_the_loop";
    delete delegation.inheritedFromParent;
    return true;
  }
  if ((delegation.policy === "auto" || delegation.policy === "isolated_auto") && manualPermission) {
    delegation.policy = "human_in_the_loop";
    delete delegation.inheritedFromParent;
    return true;
  }
  return false;
}
export interface StandaloneSideEffect {
  prepare(): void | Promise<void>;
  commit(): void;
  rollback?(): void;
  cleanup(): void;
}
/**
 * Atomically coordinate a top-level standalone session's catalog policy update
 * with a provider-specific per-turn permission file under `sessions.lock`, so
 * neither file can widen permissions if the other fails to persist.
 */
export async function reconcileStandaloneDelegationTransaction(
  selector: { id?: string; codexThreadId?: string },
  manualPermission: boolean,
  sideEffect?: StandaloneSideEffect,
  timeoutMs?: number,
  syncDir?: (dirPath: string) => void,
): Promise<boolean> {
  if (selector.id !== undefined && !SESSION_ID.test(selector.id)) return false;
  if (selector.codexThreadId !== undefined && !UUID.test(selector.codexThreadId)) return false;
  if (selector.id === undefined && selector.codexThreadId === undefined) return false;
  const catalogFile = join(home(), ".local/share/kite/sessions.json");
  if (!existsSync(catalogFile)) {
    if (!sideEffect) return false;
    try {
      await sideEffect.prepare();
      sideEffect.commit();
    } catch (error) {
      try {
        sideEffect.rollback?.();
      } catch {
        /* preserve original error */
      }
      throw error;
    } finally {
      sideEffect.cleanup();
    }
    return false;
  }
  return locked(
    join(catalogRoot(), "sessions.lock"),
    async () => {
      const targetPath = join(catalogRoot(), "sessions.json");
      const previousDiskBytes = existsSync(targetPath) ? readFileSync(targetPath) : undefined;
      const current = catalogUnlocked();
      const record = current.sessions.find((row) =>
        selector.id !== undefined
          ? row.id === selector.id
          : !row.archived &&
            row.provider === "codex" &&
            row.reference?.kind === "id" &&
            row.reference.agent === "codex" &&
            row.reference.value === selector.codexThreadId,
      );
      const changed = Boolean(record && applyStandaloneHumanTurnPolicy(record, manualPermission));
      let stagedCatalog: StagedAtomicFile | undefined;
      try {
        // Stage side effect (e.g. per-turn permission file) before staging/committing catalog.
        await sideEffect?.prepare();
        if (changed) {
          const { bytes } = prepareCatalogDisk(current);
          stagedCatalog = stageAtomicBytes(targetPath, bytes, syncDir);
        }
        stagedCatalog?.commit();
        sideEffect?.commit();
        return changed;
      } catch (error) {
        try {
          sideEffect?.rollback?.();
        } catch {
          /* preserve original error while still under sessions.lock */
        }
        if (stagedCatalog?.matchesTarget() && previousDiskBytes) {
          try {
            atomicBytes(targetPath, previousDiskBytes);
          } catch {
            /* preserve original error while still under sessions.lock */
          }
        }
        throw error;
      } finally {
        stagedCatalog?.cleanup();
        sideEffect?.cleanup();
      }
    },
    timeoutMs,
  );
}
/**
 * Verify under an already-held `sessions.lock` that an existing catalog session
 * permits the requested automatic delegation policy (`auto` or `isolated_auto`).
 */
export function assertAutoDelegationAuthorizedUnlocked(
  selector: {
    id?: string;
    codexThreadId?: string;
  },
  targetPolicy: "auto" | "isolated_auto" = "auto",
): void {
  if (selector.id !== undefined && !SESSION_ID.test(selector.id)) return;
  if (selector.codexThreadId !== undefined && !UUID.test(selector.codexThreadId)) return;
  if (selector.id === undefined && selector.codexThreadId === undefined) return;
  const current = catalogUnlocked();
  const matches = current.sessions.filter((row) =>
    selector.id !== undefined
      ? row.id === selector.id
      : row.provider === "codex" &&
        row.reference?.kind === "id" &&
        row.reference.agent === "codex" &&
        row.reference.value === selector.codexThreadId,
  );
  if (matches.length === 0) return;
  const active = matches.filter((row) => !row.archived);
  check(active.length > 0, "remote session is archived");
  for (const row of active) {
    const basePolicy = row.delegation?.policy ?? "strict";
    check(
      basePolicy !== "strict",
      "strict delegated session cannot escalate to automatic permission policy",
    );
    if (targetPolicy === "isolated_auto") {
      check(
        row.delegation?.worktreeIsolated === true,
        "a separate linked Git worktree is required",
      );
    } else {
      check(
        basePolicy === "auto" || basePolicy === "isolated_auto",
        'session cannot escalate to "auto" policy from a non-automatic delegation',
      );
    }
  }
}
/**
 * Re-verify against `sessions.json` under `sessions.lock` that an existing
 * session still permits the requested automatic delegation policy.
 */
export async function assertAutoDelegationAuthorized(
  selector: { id?: string; codexThreadId?: string },
  targetPolicy: "auto" | "isolated_auto" = "auto",
  timeoutMs?: number,
): Promise<void> {
  const catalogFile = join(home(), ".local/share/kite/sessions.json");
  if (!existsSync(catalogFile)) return;
  await locked(
    join(catalogRoot(), "sessions.lock"),
    () => {
      assertAutoDelegationAuthorizedUnlocked(selector, targetPolicy);
    },
    timeoutMs,
  );
}
/**
 * Reconcile a top-level standalone session's delegation policy when a human
 * starts a turn directly from Kite UI (never affects delegated children).
 */
export async function reconcileStandaloneDelegationOnHumanTurn(
  selector: { id?: string; codexThreadId?: string },
  manualPermission: boolean,
  timeoutMs?: number,
): Promise<boolean> {
  return reconcileStandaloneDelegationTransaction(selector, manualPermission, undefined, timeoutMs);
}
