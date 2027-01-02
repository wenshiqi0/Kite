import { existsSync, lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";
import {
  boolean,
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
function catalogStateUnlocked(): { catalog: Catalog; foreign: ObjectValue[] } {
  const { revision, sessions, foreign } = diskCatalog();
  return {
    catalog: {
      version: 1,
      revision,
      sessions: sessions.filter((record) => !sessionDeleted(record)),
      now_ms: Date.now(),
    },
    foreign,
  };
}
function prepareCatalogDisk(
  value: Catalog,
  preloadedForeign?: ObjectValue[],
  skipDeletedCheck = false,
): { next: Catalog; bytes: Buffer } {
  const next = {
    ...value,
    revision: value.revision + 1,
    now_ms: Date.now(),
    sessions: skipDeletedCheck
      ? value.sessions
      : value.sessions.filter((record) => !sessionDeleted(record)),
  };
  // Preserve future provider rows as opaque JSON, even across native CAS writes.
  const foreign = preloadedForeign ?? diskCatalog().foreign;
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
export function saveCatalogUnlocked(
  value: Catalog,
  foreign?: ObjectValue[],
  skipDeletedCheck = false,
): Catalog {
  const { next, bytes } = prepareCatalogDisk(value, foreign, skipDeletedCheck);
  atomicBytes(join(catalogRoot(), "sessions.json"), bytes);
  return next;
}
export function catalogUnlocked(): Catalog {
  return catalogStateUnlocked().catalog;
}
export const catalogRead = () => locked(join(catalogRoot(), "sessions.lock"), catalogUnlocked);
export const sessionLock = (id: string) => {
  check(SESSION_ID.test(id), "invalid session ID");
  return join(catalogRoot(), `session-${id}.lock`);
};
function prepareIncomingCatalogWrite(
  current: Catalog,
  incoming: Catalog,
): Array<{ id: string; thread: string }> {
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
  const unarchiveTargets: Array<{ id: string; thread: string }> = [];
  for (const record of incoming.sessions) {
    const previous = archived.get(record.id),
      thread = codexThread(record);
    if (!record.archived && previous && thread && thread === codexThread(previous)) {
      unarchiveTargets.push({ id: record.id, thread });
    }
  }
  return unarchiveTargets;
}

async function withSessionLocks<T>(ids: string[], fn: () => Promise<T>): Promise<T> {
  const ordered = [...new Set(ids)].sort();
  const runAt = (index: number): Promise<T> => {
    const id = ordered[index];
    if (id === undefined) return fn();
    return locked(sessionLock(id), () => runAt(index + 1));
  };
  return runAt(0);
}

export async function catalogWrite(value: unknown): Promise<Catalog | { conflict: true }> {
  // The Rust Catalog wire DTO omits the on-disk schema version.
  const request = object(value);
  const incoming = catalog({ version: 1, ...request });
  const firstPass = await locked(join(catalogRoot(), "sessions.lock"), () => {
    const { catalog: current, foreign } = catalogStateUnlocked();
    if (current.revision !== incoming.revision) {
      return { done: true as const, result: { conflict: true as const } };
    }
    const unarchiveTargets = prepareIncomingCatalogWrite(current, incoming);
    if (unarchiveTargets.length > 0) {
      return { done: false as const, unarchiveTargets };
    }
    return { done: true as const, result: saveCatalogUnlocked(incoming, foreign) };
  });
  if (firstPass.done) return firstPass.result;
  // Strictly maintain `sessionLock(id) -> sessions.lock` ordering across all Codex
  // archive/unarchive paths while keeping `sessions.lock` free during CLI execution.
  return withSessionLocks(
    firstPass.unarchiveTargets.map((target) => target.id),
    async () => {
      const verified = await locked(join(catalogRoot(), "sessions.lock"), () => {
        const { catalog: current } = catalogStateUnlocked();
        if (current.revision !== incoming.revision) {
          return { conflict: true as const, targets: [] as Array<{ id: string; thread: string }> };
        }
        return {
          conflict: false as const,
          targets: prepareIncomingCatalogWrite(current, incoming),
        };
      });
      if (verified.conflict) return { conflict: true as const };
      for (const { thread } of verified.targets) {
        await setCodexArchived(thread, false);
      }
      return locked(join(catalogRoot(), "sessions.lock"), () => {
        const { catalog: current, foreign } = catalogStateUnlocked();
        if (current.revision !== incoming.revision) return { conflict: true as const };
        const rechecked = prepareIncomingCatalogWrite(current, incoming);
        if (
          rechecked.length !== verified.targets.length ||
          rechecked.some(
            (item, idx) =>
              item.id !== verified.targets[idx]?.id ||
              item.thread !== verified.targets[idx]?.thread,
          )
        ) {
          return { conflict: true as const };
        }
        return saveCatalogUnlocked(incoming, foreign);
      });
    },
  );
}
const GRAPHEME_SEGMENTER = new Intl.Segmenter(undefined, { granularity: "grapheme" });
const SESSION_TITLE_MAX_GRAPHEMES = 48;
const TRIVIAL_TITLE_MAX_GRAPHEMES = 4;

type TitleSyncHook = (record: SessionRecord, title: string) => Promise<void> | void;
let titleSyncHook: TitleSyncHook | undefined;

export function setSessionTitleSyncHook(
  hook: TitleSyncHook | undefined,
): TitleSyncHook | undefined {
  const previous = titleSyncHook;
  titleSyncHook = hook;
  return previous;
}

export function graphemeCount(text: string): number {
  let count = 0;
  for (const _ of GRAPHEME_SEGMENTER.segment(text)) count++;
  return count;
}

export function truncateGraphemes(text: string, limit: number): string {
  if (limit <= 0) return "";
  let count = 0;
  let end = 0;
  for (const { index, segment } of GRAPHEME_SEGMENTER.segment(text)) {
    if (count >= limit) break;
    count++;
    end = index + segment.length;
  }
  return text.slice(0, end);
}

/** Sanitize and truncate a session title to <= 48 graphemes instead of rejecting. */
export function normalizedSessionTitle(value: unknown): string | undefined {
  if (typeof value !== "string") return;
  let title = value
    .replace(/[\p{Cc}\p{Zl}\p{Zp}\r\n\t]+/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
  // Strip leading markdown heading markers and wrapping quote pairs.
  title = title.replace(/^#+\s*/, "").trim();
  const quotePairs: Array<[string, string]> = [
    ['"', '"'],
    ["'", "'"],
    ["“", "”"],
    ["‘", "’"],
    ["`", "`"],
    ["「", "」"],
    ["《", "》"],
  ];
  let unwrapped = true;
  while (unwrapped && title.length >= 2) {
    unwrapped = false;
    for (const [open, close] of quotePairs) {
      if (title.startsWith(open) && title.endsWith(close)) {
        title = title.slice(open.length, title.length - close.length).trim();
        unwrapped = true;
        break;
      }
    }
  }
  title = title
    .replace(/^#+\s*/, "")
    .replace(/\s+/g, " ")
    .trim();
  if (!title) return;
  const truncated = truncateGraphemes(title, SESSION_TITLE_MAX_GRAPHEMES).trim();
  return truncated || undefined;
}

export function isTrivialSessionTitle(value: unknown): boolean {
  const cleaned = normalizedSessionTitle(value);
  return !cleaned || graphemeCount(cleaned) <= TRIVIAL_TITLE_MAX_GRAPHEMES;
}

/** Clean a raw user prompt into a concise provisional title (<= 48 graphemes). */
export function cleanProvisionalTitle(text: string): string | undefined {
  const stripped = text
    .replace(/<kite_attachments>[\s\S]*?<\/kite_attachments>/gi, " ")
    .replace(/<skill>[\s\S]*?<\/skill>/gi, " ")
    .replace(/```[\s\S]*?(?:```|$)/g, " ")
    .replace(/~~~[\s\S]*?(?:~~~|$)/g, " ");
  const lines = stripped
    .split(/\r?\n/)
    .map((line) =>
      line
        .replace(/!\[[^\]]*\]\([^)]*\)/g, " ")
        .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
        .replace(/(?:^|\s)\/[A-Za-z0-9_.:-]+/g, " ")
        .replace(/(?:^|\s)@[A-Za-z0-9_.-]+/g, " ")
        .replace(/^[\s>#*-]+/, "")
        .replace(/[*`~]+/g, "")
        .replace(/__([^_]+)__/g, "$1")
        .replace(/(^|\s)_([^_\s][^_]*)_(?=\s|$)/g, "$1$2")
        .replace(/\s+/g, " ")
        .trim(),
    )
    .filter(Boolean);
  for (const line of lines) {
    const cleaned = normalizedSessionTitle(line);
    if (cleaned) return cleaned;
  }
  return normalizedSessionTitle(stripped);
}

export interface NoteSessionOptions {
  /** Internal host callers only: skip if sessions.json does not exist yet. */
  requireExistingCatalog?: boolean;
  /** Internal host callers only: monotonic event timestamp (ms) when activity is true. */
  activityMs?: number;
}

export async function noteSession(id: string, input: unknown, options?: NoteSessionOptions) {
  const fields = object(input);
  const preview = fields.preview === undefined ? undefined : string(fields.preview);
  const rawTitle = fields.title == null ? undefined : string(fields.title);
  const title = rawTitle === undefined ? undefined : normalizedSessionTitle(rawTitle);
  const activity = fields.activity === undefined ? false : boolean(fields.activity);
  check(
    SESSION_ID.test(id) && (preview === undefined ? activity : [...preview].length <= 120),
    "invalid session preview",
  );
  if (
    options?.requireExistingCatalog &&
    !existsSync(join(home(), ".local/share/kite/sessions.json"))
  ) {
    return null;
  }
  return locked(join(catalogRoot(), "sessions.lock"), () => {
    const { catalog, foreign } = catalogStateUnlocked();
    const record = catalog.sessions.find((r) => r.id === id);
    if (!record) return null;
    // The first prompt is a provisional label. Allow upgrading an empty or
    // trivial (<= 4 graphemes) provisional title while automatic_title is true.
    const canSetProvisional =
      record.automatic_title === true &&
      Boolean(title) &&
      (!record.title || isTrivialSessionTitle(record.title));
    const provisional = canSetProvisional ? title : undefined;
    const currentUpdatedMs = Number(record.updated_ms) || 0;
    const eventMs =
      typeof options?.activityMs === "number" &&
      Number.isFinite(options.activityMs) &&
      options.activityMs > 0
        ? Math.trunc(options.activityMs)
        : Date.now();
    // Under the catalog lock, reject late activity previews whose event timestamp
    // predates the record's current activity timestamp so out-of-order writers
    // (Owner, ACP v2, ACP v1, CLI) cannot replace newer previews with stale text.
    const staleActivity = activity && currentUpdatedMs > 0 && eventMs < currentUpdatedMs;
    const effectivePreview = staleActivity ? undefined : preview;
    const previewChanged = effectivePreview !== undefined && record.preview !== effectivePreview;
    const titleChanged = Boolean(provisional && record.title !== provisional);
    const nextUpdatedMs = activity ? Math.max(currentUpdatedMs, eventMs) : currentUpdatedMs;
    const updatedChanged = activity && nextUpdatedMs !== record.updated_ms;
    if (!previewChanged && !titleChanged && !updatedChanged) {
      return { record, revision: catalog.revision };
    }
    if (previewChanged && effectivePreview !== undefined) record.preview = effectivePreview;
    if (updatedChanged) record.updated_ms = nextUpdatedMs;
    if (titleChanged && provisional) record.title = provisional;
    return { record, revision: saveCatalogUnlocked(catalog, foreign, true).revision };
  });
}

export interface AcceptTitleOptions {
  /** Keep automatic_title=true once when turn 1 was trivial so turn 2 can retitle. */
  keepAutomatic?: boolean;
}

/** A title is local catalog metadata. A late suggestion must never change a
 * named, archived, deleted or rebound session, or reorder it by activity. */
export async function acceptSessionTitle(
  id: string,
  reference: NonNullable<SessionRecord["reference"]>,
  suggestion: string,
  options?: AcceptTitleOptions,
): Promise<boolean> {
  const title = normalizedSessionTitle(suggestion);
  if (!title) return false;
  const accepted = await locked(join(catalogRoot(), "sessions.lock"), () => {
    const { catalog, foreign } = catalogStateUnlocked();
    const record = catalog.sessions.find((row) => row.id === id);
    if (
      !record ||
      record.archived ||
      record.automatic_title !== true ||
      !same(record.reference, reference)
    )
      return null;
    record.title = title;
    if (!options?.keepAutomatic) {
      record.automatic_title = false;
    }
    saveCatalogUnlocked(catalog, foreign, true);
    return { ...record };
  });
  if (!accepted) return false;
  if (titleSyncHook) {
    try {
      await titleSyncHook(accepted, title);
    } catch {
      /* best-effort sync back to provider */
    }
  }
  return true;
}

/** Explicit user rename: sanitizes & truncates to <= 48 graphemes, locks
 * automatic_title=false (including archived sessions), never bumps updated_ms,
 * and best-effort syncs accepted titles back to Codex. */
export async function renameSession(
  id: string,
  rawTitle: unknown,
): Promise<{ record: SessionRecord; revision: number } | null> {
  check(SESSION_ID.test(id), "invalid session ID");
  const title = normalizedSessionTitle(rawTitle);
  check(title, "invalid session title");
  const result = await locked(join(catalogRoot(), "sessions.lock"), () => {
    const { catalog, foreign } = catalogStateUnlocked();
    const record = catalog.sessions.find((row) => row.id === id);
    if (!record) return null;
    const changed = record.title !== title || record.automatic_title !== false;
    record.title = title;
    record.automatic_title = false;
    const revision = changed
      ? saveCatalogUnlocked(catalog, foreign, true).revision
      : catalog.revision;
    return { record: { ...record }, revision };
  });
  if (!result) return null;
  if (titleSyncHook) {
    try {
      await titleSyncHook(result.record, title);
    } catch {
      /* best-effort sync back to provider */
    }
  }
  return result;
}

/** Atomically toggle a single session's archived flag while maintaining strict
 * `sessionLock(id) -> sessions.lock` ordering with `archiveReleasedCodex` and
 * keeping `sessions.lock` released across Codex unarchive CLI calls. */
export async function archiveSession(
  id: string,
  archived: boolean,
): Promise<{ record: SessionRecord; revision: number } | null> {
  check(SESSION_ID.test(id), "invalid session ID");
  check(typeof archived === "boolean", "invalid archived flag");
  return locked(sessionLock(id), async () => {
    const firstPass = await locked(join(catalogRoot(), "sessions.lock"), () => {
      const { catalog, foreign } = catalogStateUnlocked();
      const record = catalog.sessions.find((row) => row.id === id);
      if (!record) return { done: true as const, result: null };
      if (record.archived === archived) {
        return {
          done: true as const,
          result: { record: { ...record }, revision: catalog.revision },
        };
      }
      if (!archived) {
        const thread = codexThread(record);
        if (thread) {
          return { done: false as const, thread };
        }
      }
      record.archived = archived;
      const saved = saveCatalogUnlocked(catalog, foreign, true);
      return { done: true as const, result: { record: { ...record }, revision: saved.revision } };
    });
    if (firstPass.done) return firstPass.result;
    // Unarchive Codex rollout under `sessionLock(id)` with `sessions.lock` free so
    // `archiveReleasedCodex` cannot interleave while other sessions still access catalog.
    await setCodexArchived(firstPass.thread, false);
    return locked(join(catalogRoot(), "sessions.lock"), () => {
      const { catalog, foreign } = catalogStateUnlocked();
      const record = catalog.sessions.find((row) => row.id === id);
      if (!record) return null;
      check(codexThread(record) === firstPass.thread, "session thread changed while unarchiving");
      if (record.archived === archived) {
        return { record: { ...record }, revision: catalog.revision };
      }
      record.archived = archived;
      const saved = saveCatalogUnlocked(catalog, foreign, true);
      return { record: { ...record }, revision: saved.revision };
    });
  });
}

export async function patchSessionWithRevision(
  id: string,
  fields: Partial<SessionRecord>,
): Promise<{ record: SessionRecord; revision: number }> {
  return locked(join(catalogRoot(), "sessions.lock"), () => {
    const { catalog: value, foreign } = catalogStateUnlocked();
    const record = value.sessions.find((r) => r.id === id);
    check(record, "session not found");
    Object.assign(record, fields);
    const saved = saveCatalogUnlocked(value, foreign, true);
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
      const { catalog: current, foreign } = catalogStateUnlocked();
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
          const { bytes } = prepareCatalogDisk(current, foreign, true);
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
