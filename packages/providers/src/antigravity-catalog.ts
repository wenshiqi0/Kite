import { existsSync, lstatSync, readdirSync, realpathSync, rmSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import {
  array,
  json,
  type Model,
  type ObjectValue,
  object,
  optionalString,
  RUNTIME_DEFAULTS,
  type SessionSetting,
  string,
} from "@kite/protocol";
import { atomicBytes, home, privateDir, readJson, sha256, tryLock } from "@kite/runtime";
import {
  capturePinnedCwdIdentity,
  type PinnedCwdIdentity,
  verifyPinnedCwdIdentity,
} from "./harness-recovery";

export const ANTIGRAVITY_CATALOG_CACHE_TTL_MS = 24 * 60 * 60 * 1000;
const SKIP_PERMISSIONS = "--dangerously-skip-permissions";
const CATALOG_CACHE_VERSION = 3;
const MAX_MODELS = 512;
const MAX_SKILLS = 512;
const MAX_SKILLS_CWDS = 32;
const MAX_CATALOG_FILE_BYTES = 1024 * 1024;
const MAX_SKILLS_FILE_BYTES = 1024 * 1024;
const MAX_META_FILE_BYTES = 4096;
const MAX_SKILL_NAME_CHARS = 256;
const MAX_SKILL_PATH_CHARS = 512;
const MAX_SKILL_DESCRIPTION_CHARS = 1024;
const PRUNE_SAFETY_MARGIN_MS = 60_000;
const MAX_CLOCK_SKEW_MS = 1_000;
const MAX_ASYNC_LOCK_RETRIES = 25;
const ASYNC_RETRY_BASE_MS = 10;
const ASYNC_RETRY_JITTER_MS = 15;
const CATALOG_FILE_PATTERN = /^antigravity-catalog-([0-9a-f]{64})\.json$/;
const SKILLS_FILE_PATTERN = /^antigravity-skills-([0-9a-f]{64})-([0-9a-f]{64})\.json$/;
const META_FILE_PATTERN = /^antigravity-catalog-([0-9a-f]{64})\.meta$/;

export interface AntigravitySkillEntry {
  name: string;
  description: string;
  path: string;
  enabled: true;
}

export interface AntigravityCatalogSnapshot {
  models: Model[];
  currentModel: string;
  currentEffort: string;
  mode?: SessionSetting | undefined;
  plan?: string | undefined;
  skills?: AntigravitySkillEntry[] | undefined;
}

interface HostMeta {
  epoch: string;
  rev: number;
  clearedRev: number;
}

interface ObservedHostMeta {
  epoch: string | undefined;
  rev: number;
}

interface PendingCatalogWrite {
  observedEpoch: string | undefined;
  observedRev: number;
  seq: number;
  models: Model[];
  currentModel: string;
  currentEffort: string;
  mode?: SessionSetting | undefined;
  plan?: string | undefined;
}

interface PendingSkillsWrite {
  observedEpoch: string | undefined;
  observedRev: number;
  seq: number;
  cwdKey: string;
  cwdDev?: string | undefined;
  cwdIno?: string | undefined;
  cwdBirthtimeNs?: string | undefined;
  pinnedCwd?: PinnedCwdIdentity | undefined;
  skills: AntigravitySkillEntry[];
}

interface PendingClear {
  observedEpoch: string | undefined;
  baseRev: number;
  seq: number;
}

interface PendingHostOps {
  rootDir: string;
  hostKey: string;
  lockPath: string;
  timer: ReturnType<typeof setTimeout> | undefined;
  attempts: number;
  catalog?: PendingCatalogWrite | undefined;
  skillsByFile: Map<string, PendingSkillsWrite>;
  clear?: PendingClear | undefined;
}

const pendingOpsByLock = new Map<string, PendingHostOps>();
let localOpSeq = 0;

function nextLocalOpSeq(): number {
  localOpSeq++;
  return localOpSeq;
}

export function antigravityToolPermissionSetting(turbo: boolean): SessionSetting {
  return {
    id: "tool_permission",
    name: "Tool permissions",
    currentValue: turbo ? "turbo" : "default",
    options: [
      { value: "turbo", name: "Turbo (auto-approve tools)" },
      { value: "default", name: "Use host settings" },
    ],
  };
}

export function antigravitySettingsFromCache(
  mode: SessionSetting | undefined,
  turbo: boolean,
): SessionSetting[] {
  return [...(mode && mode.id === "mode" ? [mode] : []), antigravityToolPermissionSetting(turbo)];
}

function catalogRootDirPath(env: NodeJS.ProcessEnv = process.env): string {
  return env.KITE_HARNESS_STATE_DIR || join(home(), ".local/state/kite/harnesses");
}

function catalogRootDir(env: NodeJS.ProcessEnv = process.env): string {
  return privateDir(catalogRootDirPath(env));
}

export function isHarnessStateDirManaged(
  stateDir: string | undefined,
  env: NodeJS.ProcessEnv = process.env,
): boolean {
  if (!stateDir) return false;
  return resolve(dirname(stateDir)) === resolve(catalogRootDirPath(env));
}

export function normalizeAntigravityCwd(cwd?: string): string {
  if (!cwd) return "";
  const resolved = resolve(cwd);
  try {
    return realpathSync(resolved);
  } catch {
    return resolved;
  }
}

function fileFingerprint(path: string): ObjectValue | null {
  try {
    const info = statSync(path);
    let target = path;
    try {
      target = realpathSync(path);
    } catch {
      /* keep original path if realpath fails */
    }
    return {
      path,
      realpath: target,
      dev: info.dev,
      ino: info.ino,
      mode: info.mode,
      size: info.size,
      mtimeMs: info.mtimeMs,
      ctimeMs: info.ctimeMs,
    };
  } catch {
    return null;
  }
}

function antigravityCatalogHostKey(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
): string {
  const baseCommand = command.filter((arg) => arg !== SKIP_PERMISSIONS);
  const pathFingerprints: [string, ObjectValue | null][] = [];
  const seen = new Set<string>();
  for (const arg of baseCommand) {
    if (!isAbsolute(arg) || seen.has(arg)) continue;
    seen.add(arg);
    if (existsSync(arg)) {
      pathFingerprints.push([arg, fileFingerprint(arg)]);
    }
  }
  const relevantEnv = Object.entries(env)
    .filter(([key]) => {
      if (key === "KITE_SESSION_ID" || key === "KITE_HARNESS_STATE_DIR") return false;
      return (
        key.startsWith("KITE_") ||
        key === "HOME" ||
        key === "GEMINI_API_KEY" ||
        key === "AGY_ADC_AUTH"
      );
    })
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return sha256(
    JSON.stringify({
      version: CATALOG_CACHE_VERSION,
      platform: process.platform,
      command: baseCommand,
      paths: pathFingerprints,
      defaults: RUNTIME_DEFAULTS.providers.antigravity ?? null,
      env: relevantEnv,
    }),
  );
}

export function antigravityCatalogCachePath(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
): string {
  const key = antigravityCatalogHostKey(command, env);
  return join(catalogRootDir(env), `antigravity-catalog-${key}.json`);
}

export function antigravitySkillsCachePath(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
  cwd?: string,
): string {
  const hostKey = antigravityCatalogHostKey(command, env);
  const cwdHash = sha256(normalizeAntigravityCwd(cwd));
  return join(catalogRootDir(env), `antigravity-skills-${hostKey}-${cwdHash}.json`);
}

function hostLockPath(rootDir: string, hostKey: string): string {
  return join(rootDir, `antigravity-catalog-${hostKey}.lock`);
}

function hostMetaPath(rootDir: string, hostKey: string): string {
  return join(rootDir, `antigravity-catalog-${hostKey}.meta`);
}

function tryAcquireHostLock(rootDir: string, hostKey: string): (() => void) | undefined {
  try {
    return tryLock(hostLockPath(rootDir, hostKey));
  } catch {
    return undefined;
  }
}

function parseTimestamp(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) && value > 0 ? value : null;
}

function parseNonNegInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function parsePositiveInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : null;
}

function parseEpoch(value: unknown): string | null {
  if (typeof value !== "string" || value.length === 0 || value.length > 128) return null;
  return hasControlChar(value) ? null : value;
}

function parseBigIntId(value: unknown): string | null {
  return typeof value === "string" && /^\d+$/.test(value) ? value : null;
}

function parsePositiveBigIntId(value: unknown): string | null {
  const parsed = parseBigIntId(value);
  if (parsed === null) return null;
  try {
    return BigInt(parsed) > 0n ? parsed : null;
  } catch {
    return null;
  }
}

function readHostMetaRaw(rootDir: string, hostKey: string): HostMeta | null {
  try {
    const path = hostMetaPath(rootDir, hostKey);
    if (!existsSync(path)) return null;
    const raw = object(readJson(path, MAX_META_FILE_BYTES));
    const epoch = parseEpoch(raw.epoch);
    const rev = parseNonNegInt(raw.rev);
    const clearedRev = parseNonNegInt(raw.clearedRev);
    if (epoch === null || rev === null || clearedRev === null) return null;
    return { epoch, rev: Math.max(rev, clearedRev), clearedRev };
  } catch {
    return null;
  }
}

function scanSurvivingHostFiles(
  rootDir: string,
  hostKey: string,
): { maxRev: number; maxClearedRev: number; sharedEpoch: string | undefined } {
  let maxRev = 0;
  let maxClearedRev = 0;
  let sharedEpoch: string | undefined;
  let epochConflict = false;
  let sawUnstampedEpoch = false;

  const record = (info: ReturnType<typeof inspectExistingFileState>) => {
    if (!info.valid) return;
    if (info.rev !== undefined && info.rev > maxRev) {
      maxRev = info.rev;
    }
    if (info.clearedRev !== undefined && info.clearedRev > maxClearedRev) {
      maxClearedRev = info.clearedRev;
    }
    if (info.epoch === undefined) {
      sawUnstampedEpoch = true;
    } else if (sharedEpoch === undefined) {
      sharedEpoch = info.epoch;
    } else if (sharedEpoch !== info.epoch) {
      epochConflict = true;
    }
  };

  record(
    inspectExistingFileState(
      join(rootDir, `antigravity-catalog-${hostKey}.json`),
      MAX_CATALOG_FILE_BYTES,
    ),
  );
  try {
    const skillsPrefix = `antigravity-skills-${hostKey}-`;
    for (const name of readdirSync(rootDir)) {
      if (!SKILLS_FILE_PATTERN.test(name) || !name.startsWith(skillsPrefix)) continue;
      record(inspectExistingFileState(join(rootDir, name), MAX_SKILLS_FILE_BYTES));
    }
  } catch {
    /* best-effort scan when .meta is missing or corrupt */
  }
  return {
    maxRev: Math.max(maxRev, maxClearedRev),
    maxClearedRev,
    sharedEpoch: !epochConflict && !sawUnstampedEpoch ? sharedEpoch : undefined,
  };
}

function observeHostMeta(rootDir: string, hostKey: string): ObservedHostMeta {
  const stored = readHostMetaRaw(rootDir, hostKey);
  if (stored) {
    return { epoch: stored.epoch, rev: stored.rev };
  }
  const surviving = scanSurvivingHostFiles(rootDir, hostKey);
  if (surviving.maxRev > 0) {
    return { epoch: surviving.sharedEpoch, rev: surviving.maxRev };
  }
  return { epoch: undefined, rev: 0 };
}

function readOrHealHostMetaLocked(rootDir: string, hostKey: string): HostMeta {
  const stored = readHostMetaRaw(rootDir, hostKey);
  if (stored) return stored;
  const surviving = scanSurvivingHostFiles(rootDir, hostKey);
  if (surviving.maxRev > 0) {
    const healed: HostMeta = {
      epoch: surviving.sharedEpoch ?? crypto.randomUUID(),
      rev: Math.max(surviving.maxRev, surviving.maxClearedRev),
      clearedRev: surviving.maxClearedRev,
    };
    writeHostMetaLocked(rootDir, hostKey, healed);
    return healed;
  }
  // When .meta existed on disk but was corrupt and no data files remain, fence rev 0
  // in addition to rotating the epoch so even unstamped pre-corruption retries are blocked.
  const metaCorrupt = existsSync(hostMetaPath(rootDir, hostKey));
  const fresh: HostMeta = {
    epoch: crypto.randomUUID(),
    rev: metaCorrupt ? 1 : 0,
    clearedRev: metaCorrupt ? 1 : 0,
  };
  writeHostMetaLocked(rootDir, hostKey, fresh);
  return fresh;
}

function writeHostMetaLocked(rootDir: string, hostKey: string, meta: HostMeta): void {
  const normalized: HostMeta = {
    epoch: meta.epoch,
    rev: Math.max(meta.rev, meta.clearedRev),
    clearedRev: meta.clearedRev,
  };
  atomicBytes(hostMetaPath(rootDir, hostKey), Buffer.from(JSON.stringify(normalized)));
}

function parseModeSetting(raw: unknown): SessionSetting | undefined {
  if (raw === undefined || raw === null) return undefined;
  const row = object(raw);
  const id = string(row.id);
  if (id !== "mode") return undefined;
  const name = string(row.name);
  const currentValue = string(row.currentValue);
  const options = array(row.options).map((entry) => {
    const item = object(entry);
    return { value: string(item.value), name: string(item.name) };
  });
  if (options.length === 0 || options.length > 32) return undefined;
  if (!options.some((option) => option.value === currentValue)) return undefined;
  return { id, name, currentValue, options };
}

function parseModel(raw: unknown): Model {
  const row = object(raw);
  const model = string(row.model);
  if (!model) throw new Error("invalid model id");
  const supportedReasoningEfforts = array(row.supportedReasoningEfforts).map((entry) => {
    const item = object(entry);
    return {
      reasoningEffort: string(item.reasoningEffort),
      description: optionalString(item.description),
    };
  });
  const inputModalities = array(row.inputModalities).map(string);
  return {
    model,
    displayName: string(row.displayName),
    description: optionalString(row.description),
    hidden: row.hidden === true,
    isDefault: row.isDefault === true,
    inputModalities,
    supportedReasoningEfforts,
    defaultReasoningEffort: optionalString(row.defaultReasoningEffort),
  };
}

function truncateChars(value: string, maxChars: number): string {
  if (value.length <= maxChars) return value;
  return [...value].slice(0, maxChars).join("");
}

function hasControlChar(value: string): boolean {
  for (const ch of value) {
    const code = ch.charCodeAt(0);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

function validSkillName(name: string): boolean {
  if (!name || name.length > MAX_SKILL_NAME_CHARS) return false;
  for (const ch of name) {
    const code = ch.charCodeAt(0);
    if (code <= 32 || code === 127) return false;
  }
  return true;
}

function parseSkills(raw: unknown): AntigravitySkillEntry[] {
  if (raw === undefined || raw === null) return [];
  const seen = new Set<string>();
  const items: AntigravitySkillEntry[] = [];
  for (const entry of array(raw)) {
    if (items.length >= MAX_SKILLS) break;
    const row = object(entry);
    if (row.enabled !== true) continue;
    const name = optionalString(row.name).trim();
    const path = optionalString(row.path).trim();
    if (
      !validSkillName(name) ||
      !path ||
      !path.startsWith("/") ||
      path.length > MAX_SKILL_PATH_CHARS ||
      hasControlChar(path)
    ) {
      continue;
    }
    if (seen.has(path)) continue;
    seen.add(path);
    items.push({
      name,
      description: truncateChars(
        optionalString(row.description).trim(),
        MAX_SKILL_DESCRIPTION_CHARS,
      ),
      path,
      enabled: true,
    });
  }
  return items;
}

function buildCatalogBytes(
  entry: PendingCatalogWrite,
  epoch: string,
  rev: number,
  clearedRev: number,
  at: number,
): Buffer | null {
  const payload = json({
    version: CATALOG_CACHE_VERSION,
    epoch,
    rev,
    clearedRev,
    at,
    models: entry.models,
    currentModel: entry.currentModel,
    currentEffort: entry.currentEffort,
    ...(entry.mode ? { mode: entry.mode } : {}),
    ...(entry.plan ? { plan: entry.plan } : {}),
  });
  const bytes = Buffer.from(JSON.stringify(payload));
  return bytes.byteLength <= MAX_CATALOG_FILE_BYTES ? bytes : null;
}

function buildBoundedSkillsBytes(
  entry: PendingSkillsWrite,
  epoch: string,
  rev: number,
  clearedRev: number,
  at: number,
): Buffer | null {
  let bounded = entry.skills;
  while (bounded.length > 0) {
    const payload = json({
      version: CATALOG_CACHE_VERSION,
      epoch,
      rev,
      clearedRev,
      at,
      cwd: entry.cwdKey,
      ...(entry.cwdDev !== undefined && entry.cwdIno !== undefined
        ? {
            cwdDev: entry.cwdDev,
            cwdIno: entry.cwdIno,
            ...(entry.cwdBirthtimeNs !== undefined ? { cwdBirthtimeNs: entry.cwdBirthtimeNs } : {}),
          }
        : {}),
      skills: bounded,
    });
    const bytes = Buffer.from(JSON.stringify(payload));
    if (bytes.byteLength <= MAX_SKILLS_FILE_BYTES) return bytes;
    const ratio = MAX_SKILLS_FILE_BYTES / bytes.byteLength;
    const nextLen = Math.min(bounded.length - 1, Math.floor(bounded.length * ratio));
    bounded = bounded.slice(0, Math.max(0, nextLen));
  }
  return null;
}

interface ResolvedSkillsCwdTarget {
  cwdKey: string;
  cwdDev?: string | undefined;
  cwdIno?: string | undefined;
  cwdBirthtimeNs?: string | undefined;
  pinnedCwd?: PinnedCwdIdentity | undefined;
}

function resolveSkillsCwdTarget(
  cwd: string | undefined,
  pinnedCwd: PinnedCwdIdentity | undefined,
): ResolvedSkillsCwdTarget | null {
  if (pinnedCwd !== undefined) {
    try {
      verifyPinnedCwdIdentity(pinnedCwd);
    } catch {
      return null;
    }
    return {
      cwdKey: pinnedCwd.cwd,
      cwdDev: pinnedCwd.dev,
      cwdIno: pinnedCwd.ino,
      cwdBirthtimeNs: pinnedCwd.birthtimeNs,
      pinnedCwd,
    };
  }
  if (!cwd) return { cwdKey: "" };
  const captured = capturePinnedCwdIdentity(cwd);
  if (captured) {
    return {
      cwdKey: captured.cwd,
      cwdDev: captured.dev,
      cwdIno: captured.ino,
      cwdBirthtimeNs: captured.birthtimeNs,
      pinnedCwd: captured,
    };
  }
  return { cwdKey: normalizeAntigravityCwd(cwd) };
}

/**
 * Inspects an existing cache file under lock (or during recovery scan).
 * Returns `{ valid: false }` if missing/corrupt/unparseable, or `{ valid: true, rev, epoch }`
 * where `rev` / `epoch` may be `undefined` for legacy unversioned v3 files.
 */
function inspectExistingFileState(
  filePath: string,
  maxBytes: number,
):
  | { valid: false }
  | {
      valid: true;
      rev: number | undefined;
      epoch: string | undefined;
      clearedRev: number | undefined;
    } {
  try {
    if (!existsSync(filePath)) return { valid: false };
    const raw = object(readJson(filePath, maxBytes));
    if (raw.version !== CATALOG_CACHE_VERSION) return { valid: false };
    if (parseTimestamp(raw.at) === null) return { valid: false };
    let rev: number | undefined;
    if (raw.rev !== undefined) {
      const parsedRev = parsePositiveInt(raw.rev);
      if (parsedRev === null) return { valid: false };
      rev = parsedRev;
    }
    let epoch: string | undefined;
    if (raw.epoch !== undefined) {
      const parsedEpoch = parseEpoch(raw.epoch);
      if (parsedEpoch === null) return { valid: false };
      epoch = parsedEpoch;
    }
    let clearedRev: number | undefined;
    if (raw.clearedRev !== undefined) {
      const parsedClearedRev = parseNonNegInt(raw.clearedRev);
      if (parsedClearedRev === null) return { valid: false };
      clearedRev = parsedClearedRev;
    }
    return { valid: true, rev, epoch, clearedRev };
  } catch {
    return { valid: false };
  }
}

function readAntigravitySkillsFile(
  rootDir: string,
  hostKey: string,
  cwd: string | undefined,
  now: number,
  ttlMs: number,
  meta: HostMeta | null,
  catalogEpoch: string | undefined,
  catalogClearedRev: number | undefined,
): AntigravitySkillEntry[] | undefined {
  try {
    const cwdKey = normalizeAntigravityCwd(cwd);
    const skillsFile = join(rootDir, `antigravity-skills-${hostKey}-${sha256(cwdKey)}.json`);
    if (!existsSync(skillsFile)) return undefined;
    const raw = object(readJson(skillsFile, MAX_SKILLS_FILE_BYTES));
    if (raw.version !== CATALOG_CACHE_VERSION) return undefined;
    let rev: number | undefined;
    if (raw.rev !== undefined) {
      const parsedRev = parsePositiveInt(raw.rev);
      if (parsedRev === null) return undefined;
      rev = parsedRev;
    }
    let epoch: string | undefined;
    if (raw.epoch !== undefined) {
      const parsedEpoch = parseEpoch(raw.epoch);
      if (parsedEpoch === null) return undefined;
      epoch = parsedEpoch;
    }
    if (raw.clearedRev !== undefined && parseNonNegInt(raw.clearedRev) === null) {
      return undefined;
    }
    if (meta && epoch !== undefined && epoch !== meta.epoch) return undefined;
    if (catalogEpoch !== undefined && epoch !== undefined && epoch !== catalogEpoch) {
      return undefined;
    }
    const effectiveClearedRev = Math.max(meta?.clearedRev ?? 0, catalogClearedRev ?? 0);
    if (effectiveClearedRev > 0 && (rev === undefined || rev < effectiveClearedRev)) {
      return undefined;
    }
    const at = parseTimestamp(raw.at);
    if (at === null) return undefined;
    const age = now - at;
    if (!Number.isFinite(age) || age < -MAX_CLOCK_SKEW_MS || age >= ttlMs) return undefined;
    if (typeof raw.cwd !== "string" || raw.cwd !== cwdKey) return undefined;
    const hasDev = raw.cwdDev !== undefined;
    const hasIno = raw.cwdIno !== undefined;
    const hasBirthtimeNs = raw.cwdBirthtimeNs !== undefined;
    if (hasDev !== hasIno) return undefined;
    if (hasBirthtimeNs && !hasDev) return undefined;
    if (hasDev && hasIno) {
      const cwdDev = parseBigIntId(raw.cwdDev);
      const cwdIno = parseBigIntId(raw.cwdIno);
      if (cwdDev === null || cwdIno === null || !cwdKey) return undefined;
      let cwdBirthtimeNs: string | undefined;
      if (hasBirthtimeNs) {
        const parsedBtime = parsePositiveBigIntId(raw.cwdBirthtimeNs);
        if (parsedBtime === null) return undefined;
        cwdBirthtimeNs = parsedBtime;
      }
      try {
        verifyPinnedCwdIdentity({
          cwd: cwdKey,
          dev: cwdDev,
          ino: cwdIno,
          ...(cwdBirthtimeNs !== undefined ? { birthtimeNs: cwdBirthtimeNs } : {}),
        });
      } catch {
        return undefined;
      }
    }
    const skills = parseSkills(raw.skills);
    return skills.length > 0 ? skills : undefined;
  } catch {
    return undefined;
  }
}

function readVerifiedExpiredAt(
  filePath: string,
  maxBytes: number,
  now: number,
  ttlMs: number,
): boolean {
  try {
    const raw = object(readJson(filePath, maxBytes));
    const at = parseTimestamp(raw.at);
    if (at === null) return false;
    return now - at >= ttlMs;
  } catch {
    return false;
  }
}

function isCacheFileExpired(
  candidate: string,
  isCatalog: boolean,
  now: number,
  ttlMs: number,
): boolean {
  const stat = lstatSync(candidate, { bigint: true });
  if (!stat.isFile()) return false;
  const mtimeMs = Number(stat.mtimeNs / 1_000_000n);
  const mtimeAge = now - mtimeMs;
  if (mtimeAge >= ttlMs + PRUNE_SAFETY_MARGIN_MS) return true;
  if (mtimeAge < PRUNE_SAFETY_MARGIN_MS) return false;
  return readVerifiedExpiredAt(
    candidate,
    isCatalog ? MAX_CATALOG_FILE_BYTES : MAX_SKILLS_FILE_BYTES,
    now,
    ttlMs,
  );
}

function isMetaSidecarExpired(candidate: string, now: number, ttlMs: number): boolean {
  const stat = lstatSync(candidate, { bigint: true });
  if (!stat.isFile()) return false;
  const mtimeMs = Number(stat.mtimeNs / 1_000_000n);
  return now - mtimeMs >= ttlMs + PRUNE_SAFETY_MARGIN_MS;
}

function readSkillsTimestamp(filePath: string): number | null {
  try {
    const raw = object(readJson(filePath, MAX_SKILLS_FILE_BYTES));
    return parseTimestamp(raw.at);
  } catch {
    return null;
  }
}

interface PruneCandidate {
  name: string;
  kind: "catalog" | "skills" | "meta";
}

/**
 * Prunes expired/excess cache files for `hostKey` while holding `hostKey`'s kernel
 * `flock`, and collects expired-looking candidates belonging to other host keys for
 * separate lock-protected cleanup once `hostKey`'s lock has been released.
 */
function pruneOwnedHostFilesLocked(
  rootDir: string,
  hostKey: string,
  skipNames: ReadonlySet<string>,
  now: number,
): Map<string, PruneCandidate[]> {
  const otherHostCandidates = new Map<string, PruneCandidate[]>();
  try {
    const ttlMs = ANTIGRAVITY_CATALOG_CACHE_TTL_MS;
    const hostSkillsFiles: { name: string; path: string; sortAt: number; mtimeNs: bigint }[] = [];
    for (const name of readdirSync(rootDir)) {
      const catalogMatch = CATALOG_FILE_PATTERN.exec(name);
      const skillsMatch = catalogMatch ? null : SKILLS_FILE_PATTERN.exec(name);
      const metaMatch = catalogMatch || skillsMatch ? null : META_FILE_PATTERN.exec(name);
      const ownerHostKey = catalogMatch?.[1] ?? skillsMatch?.[1] ?? metaMatch?.[1];
      if (!ownerHostKey) continue;
      const kind: PruneCandidate["kind"] = catalogMatch
        ? "catalog"
        : skillsMatch
          ? "skills"
          : "meta";
      const candidate = join(rootDir, name);

      if (ownerHostKey !== hostKey) {
        try {
          const expired =
            kind === "meta"
              ? isMetaSidecarExpired(candidate, now, ttlMs)
              : isCacheFileExpired(candidate, kind === "catalog", now, ttlMs);
          if (expired) {
            const list = otherHostCandidates.get(ownerHostKey) ?? [];
            list.push({ name, kind });
            otherHostCandidates.set(ownerHostKey, list);
          }
        } catch {
          /* ignore transient stat/read failures on sibling host files */
        }
        continue;
      }

      if (kind === "meta") continue;

      if (skipNames.has(name)) {
        if (skillsMatch) {
          try {
            const stat = lstatSync(candidate, { bigint: true });
            if (stat.isFile()) {
              hostSkillsFiles.push({
                name,
                path: candidate,
                sortAt: now,
                mtimeNs: stat.mtimeNs,
              });
            }
          } catch {
            /* ignore stat errors on skipped entry */
          }
        }
        continue;
      }

      try {
        if (isCacheFileExpired(candidate, kind === "catalog", now, ttlMs)) {
          rmSync(candidate, { force: true });
          continue;
        }
        if (skillsMatch) {
          const stat = lstatSync(candidate, { bigint: true });
          if (stat.isFile()) {
            const mtimeMs = Number(stat.mtimeNs / 1_000_000n);
            const at = readSkillsTimestamp(candidate);
            hostSkillsFiles.push({
              name,
              path: candidate,
              sortAt: at ?? mtimeMs,
              mtimeNs: stat.mtimeNs,
            });
          }
        }
      } catch {
        /* ignore individual prune failures */
      }
    }

    if (hostSkillsFiles.length > MAX_SKILLS_CWDS) {
      hostSkillsFiles.sort((a, b) => {
        if (a.sortAt !== b.sortAt) return a.sortAt - b.sortAt;
        if (a.mtimeNs !== b.mtimeNs) return a.mtimeNs < b.mtimeNs ? -1 : 1;
        return a.name < b.name ? -1 : a.name > b.name ? 1 : 0;
      });
      let toRemove = hostSkillsFiles.length - MAX_SKILLS_CWDS;
      for (const entry of hostSkillsFiles) {
        if (toRemove <= 0) break;
        if (skipNames.has(entry.name)) continue;
        try {
          rmSync(entry.path, { force: true });
          toRemove--;
        } catch {
          /* ignore individual prune failures */
        }
      }
    }
  } catch {
    /* stale cache pruning is strictly best-effort */
  }
  return otherHostCandidates;
}

function hostHasDataFiles(rootDir: string, hostKey: string): boolean {
  if (existsSync(join(rootDir, `antigravity-catalog-${hostKey}.json`))) return true;
  const skillsPrefix = `antigravity-skills-${hostKey}-`;
  for (const name of readdirSync(rootDir)) {
    if (SKILLS_FILE_PATTERN.test(name) && name.startsWith(skillsPrefix)) return true;
  }
  return false;
}

function pruneOtherHostFiles(
  rootDir: string,
  otherHostCandidates: ReadonlyMap<string, PruneCandidate[]>,
): void {
  const ttlMs = ANTIGRAVITY_CATALOG_CACHE_TTL_MS;
  for (const [otherHostKey, entries] of otherHostCandidates) {
    let unlockOther: (() => void) | undefined;
    try {
      unlockOther = tryAcquireHostLock(rootDir, otherHostKey);
      if (!unlockOther) continue;
      const checkNow = Date.now();
      for (const { name, kind } of entries) {
        if (kind === "meta") continue;
        const candidate = join(rootDir, name);
        try {
          // Re-stat and re-verify expiry inside the target host's kernel flock to eliminate TOCTOU.
          if (isCacheFileExpired(candidate, kind === "catalog", checkNow, ttlMs)) {
            rmSync(candidate, { force: true });
          }
        } catch {
          /* ignore individual prune failures */
        }
      }
      for (const { name, kind } of entries) {
        if (kind !== "meta") continue;
        const candidate = join(rootDir, name);
        try {
          if (
            isMetaSidecarExpired(candidate, checkNow, ttlMs) &&
            !hostHasDataFiles(rootDir, otherHostKey)
          ) {
            rmSync(candidate, { force: true });
          }
        } catch {
          /* ignore individual prune failures */
        }
      }
    } catch {
      /* sibling pruning is strictly best-effort */
    } finally {
      unlockOther?.();
    }
  }
}

function shouldKeepOnClear(
  filePath: string,
  maxBytes: number,
  clearBaseRev: number,
  currentEpoch: string,
): boolean {
  const existing = inspectExistingFileState(filePath, maxBytes);
  return (
    existing.valid &&
    existing.rev !== undefined &&
    (existing.epoch === undefined || existing.epoch === currentEpoch) &&
    existing.rev > clearBaseRev
  );
}

function applyClearLocked(
  dir: string,
  hostKey: string,
  clearBaseRev: number,
  currentMeta: HostMeta,
): HostMeta {
  const nextClearedRev = Math.max(currentMeta.clearedRev, clearBaseRev + 1);
  // Rotate the host epoch whenever no post-clear files can survive so both epoch and
  // clearedRev independently fence out pre-clear delayed writes even if .meta is later lost.
  const rotateEpoch = currentMeta.rev <= clearBaseRev;
  const nextMeta: HostMeta = {
    epoch: rotateEpoch ? crypto.randomUUID() : currentMeta.epoch,
    rev: Math.max(currentMeta.rev, nextClearedRev),
    clearedRev: nextClearedRev,
  };
  // Advance and persist meta FIRST so concurrent readers immediately observe the clear fence.
  writeHostMetaLocked(dir, hostKey, nextMeta);

  const catalogPath = join(dir, `antigravity-catalog-${hostKey}.json`);
  if (
    existsSync(catalogPath) &&
    (rotateEpoch ||
      !shouldKeepOnClear(catalogPath, MAX_CATALOG_FILE_BYTES, clearBaseRev, currentMeta.epoch))
  ) {
    rmSync(catalogPath, { force: true });
  }
  const skillsPrefix = `antigravity-skills-${hostKey}-`;
  for (const name of readdirSync(dir)) {
    if (SKILLS_FILE_PATTERN.test(name) && name.startsWith(skillsPrefix)) {
      const skillsPath = join(dir, name);
      try {
        if (
          rotateEpoch ||
          !shouldKeepOnClear(skillsPath, MAX_SKILLS_FILE_BYTES, clearBaseRev, currentMeta.epoch)
        ) {
          rmSync(skillsPath, { force: true });
        }
      } catch {
        /* ignore individual skills cache removal errors */
      }
    }
  }
  return nextMeta;
}

function executeHostOpsLocked(
  rootDir: string,
  hostKey: string,
  pendingClear: PendingClear | undefined,
  catalog: PendingCatalogWrite | undefined,
  skillsByFile: ReadonlyMap<string, PendingSkillsWrite>,
  initialMeta?: HostMeta,
): Map<string, PruneCandidate[]> {
  const preMeta = initialMeta ?? readOrHealHostMetaLocked(rootDir, hostKey);
  let meta = preMeta;
  if (
    pendingClear !== undefined &&
    (pendingClear.observedEpoch === undefined || pendingClear.observedEpoch === preMeta.epoch)
  ) {
    meta = applyClearLocked(rootDir, hostKey, pendingClear.baseRev, meta);
  }

  const now = Date.now();
  const catalogFile = join(rootDir, `antigravity-catalog-${hostKey}.json`);
  const skipNames = new Set<string>([basename(catalogFile)]);
  let batchRev: number | undefined;

  const allocWriteRev = (): number => {
    if (batchRev === undefined) {
      batchRev = Math.max(meta.rev, meta.clearedRev) + 1;
    }
    return batchRev;
  };

  const isWriteAllowed = (
    observedEpoch: string | undefined,
    observedRev: number,
    seq: number,
    targetPath: string,
    maxBytes: number,
  ): boolean => {
    // Epoch fence: any write bound to a superseded epoch (e.g. before clear() + .meta deletion)
    // must never resurrect data under a newly healed epoch.
    if (observedEpoch !== undefined && observedEpoch !== preMeta.epoch) return false;
    // External clear fence: any clear committed before this lock acquisition beyond observedRev fences this write.
    if (observedRev < preMeta.clearedRev) return false;
    // Same-process clear fence: if a local clear followed this write in the same process, skip it.
    if (pendingClear !== undefined && seq <= pendingClear.seq) return false;
    // Per-file stale overwrite guard: skip if another writer already committed a newer revision of this target file.
    const existing = inspectExistingFileState(targetPath, maxBytes);
    if (
      existing.valid &&
      existing.rev !== undefined &&
      (existing.epoch === undefined || existing.epoch === preMeta.epoch) &&
      observedRev < existing.rev
    ) {
      return false;
    }
    return true;
  };

  let catalogBytes: Buffer | null = null;
  if (
    catalog &&
    isWriteAllowed(
      catalog.observedEpoch,
      catalog.observedRev,
      catalog.seq,
      catalogFile,
      MAX_CATALOG_FILE_BYTES,
    )
  ) {
    catalogBytes = buildCatalogBytes(catalog, meta.epoch, allocWriteRev(), meta.clearedRev, now);
  }

  const skillsWrites: { fileName: string; path: string; bytes: Buffer }[] = [];
  for (const [fileName, entry] of skillsByFile) {
    if (entry.pinnedCwd) {
      try {
        verifyPinnedCwdIdentity(entry.pinnedCwd);
      } catch {
        continue;
      }
    }
    const skillsPath = join(rootDir, fileName);
    if (
      !isWriteAllowed(
        entry.observedEpoch,
        entry.observedRev,
        entry.seq,
        skillsPath,
        MAX_SKILLS_FILE_BYTES,
      )
    ) {
      continue;
    }
    const bytes = buildBoundedSkillsBytes(entry, meta.epoch, allocWriteRev(), meta.clearedRev, now);
    if (bytes) {
      skillsWrites.push({ fileName, path: skillsPath, bytes });
    }
  }

  const wroteAnything = catalogBytes !== null || skillsWrites.length > 0;
  if (wroteAnything && batchRev !== undefined) {
    // Persist the advanced revision before data writes so any concurrent contending
    // writer/clearer immediately observes the new revision instead of a stale one.
    meta = { epoch: meta.epoch, rev: Math.max(meta.rev, batchRev), clearedRev: meta.clearedRev };
    writeHostMetaLocked(rootDir, hostKey, meta);
  }
  if (catalogBytes) {
    atomicBytes(catalogFile, catalogBytes);
  }
  for (const item of skillsWrites) {
    atomicBytes(item.path, item.bytes);
    skipNames.add(item.fileName);
  }

  if (!wroteAnything) return new Map();
  return pruneOwnedHostFilesLocked(rootDir, hostKey, skipNames, now);
}

function takePendingHostOps(lockPath: string): PendingHostOps | undefined {
  const existing = pendingOpsByLock.get(lockPath);
  if (!existing) return undefined;
  if (existing.timer) clearTimeout(existing.timer);
  existing.timer = undefined;
  pendingOpsByLock.delete(lockPath);
  return existing;
}

function isNewerPendingWrite(
  incoming: { observedEpoch: string | undefined; observedRev: number; seq: number },
  existing: { observedEpoch: string | undefined; observedRev: number; seq: number } | undefined,
): boolean {
  if (!existing) return true;
  if (incoming.observedEpoch !== existing.observedEpoch) {
    return incoming.seq > existing.seq;
  }
  if (incoming.observedRev !== existing.observedRev) {
    return incoming.observedRev > existing.observedRev;
  }
  return incoming.seq > existing.seq;
}

function mergePendingWrite(
  ops: PendingHostOps,
  catalog: PendingCatalogWrite | undefined,
  skillsEntry: { fileName: string; entry: PendingSkillsWrite } | undefined,
): void {
  if (catalog && (ops.clear === undefined || catalog.seq > ops.clear.seq)) {
    if (isNewerPendingWrite(catalog, ops.catalog)) {
      ops.catalog = catalog;
    }
  }
  if (skillsEntry && (ops.clear === undefined || skillsEntry.entry.seq > ops.clear.seq)) {
    const prev = ops.skillsByFile.get(skillsEntry.fileName);
    if (isNewerPendingWrite(skillsEntry.entry, prev)) {
      ops.skillsByFile.delete(skillsEntry.fileName);
      ops.skillsByFile.set(skillsEntry.fileName, skillsEntry.entry);
      while (ops.skillsByFile.size > MAX_SKILLS_CWDS) {
        const oldest = ops.skillsByFile.keys().next().value;
        if (oldest === undefined) break;
        ops.skillsByFile.delete(oldest);
      }
    }
  }
}

function mergePendingClear(ops: PendingHostOps, clear: PendingClear): void {
  if (ops.clear === undefined) {
    ops.clear = clear;
  } else if (ops.clear.observedEpoch !== clear.observedEpoch) {
    if (clear.seq > ops.clear.seq) ops.clear = clear;
  } else {
    ops.clear = {
      observedEpoch: clear.observedEpoch,
      baseRev: Math.max(ops.clear.baseRev, clear.baseRev),
      seq: Math.max(ops.clear.seq, clear.seq),
    };
  }
  if (ops.catalog && ops.catalog.seq <= ops.clear.seq) {
    ops.catalog = undefined;
  }
  for (const [fileName, entry] of ops.skillsByFile) {
    if (entry.seq <= ops.clear.seq) {
      ops.skillsByFile.delete(fileName);
    }
  }
}

function schedulePendingHostRetry(ops: PendingHostOps): void {
  if (ops.timer) return;
  const delay = ASYNC_RETRY_BASE_MS + Math.floor(Math.random() * ASYNC_RETRY_JITTER_MS);
  ops.timer = setTimeout(() => {
    ops.timer = undefined;
    if (pendingOpsByLock.get(ops.lockPath) !== ops) return;
    if (!existsSync(ops.rootDir)) {
      pendingOpsByLock.delete(ops.lockPath);
      return;
    }
    const unlock = tryAcquireHostLock(ops.rootDir, ops.hostKey);
    if (!unlock) {
      ops.attempts++;
      if (ops.attempts < MAX_ASYNC_LOCK_RETRIES) {
        schedulePendingHostRetry(ops);
      } else {
        pendingOpsByLock.delete(ops.lockPath);
      }
      return;
    }
    pendingOpsByLock.delete(ops.lockPath);
    let otherHostCandidates = new Map<string, PruneCandidate[]>();
    try {
      otherHostCandidates = executeHostOpsLocked(
        ops.rootDir,
        ops.hostKey,
        ops.clear,
        ops.catalog,
        ops.skillsByFile,
      );
    } catch {
      /* async retry persistence is strictly best-effort */
    } finally {
      unlock();
    }
    if (otherHostCandidates.size > 0) {
      pruneOtherHostFiles(ops.rootDir, otherHostCandidates);
    }
  }, delay);
}

function getOrCreatePendingHostOps(rootDir: string, hostKey: string): PendingHostOps {
  const lockPath = hostLockPath(rootDir, hostKey);
  let ops = pendingOpsByLock.get(lockPath);
  if (!ops) {
    ops = {
      rootDir,
      hostKey,
      lockPath,
      timer: undefined,
      attempts: 0,
      skillsByFile: new Map(),
    };
    pendingOpsByLock.set(lockPath, ops);
  }
  return ops;
}

function enqueuePendingWrite(
  rootDir: string,
  hostKey: string,
  catalog: PendingCatalogWrite | undefined,
  skillsEntry: { fileName: string; entry: PendingSkillsWrite } | undefined,
): void {
  const ops = getOrCreatePendingHostOps(rootDir, hostKey);
  ops.attempts = 0;
  mergePendingWrite(ops, catalog, skillsEntry);
  schedulePendingHostRetry(ops);
}

function enqueuePendingClear(rootDir: string, hostKey: string, clear: PendingClear): void {
  const ops = getOrCreatePendingHostOps(rootDir, hostKey);
  ops.attempts = 0;
  mergePendingClear(ops, clear);
  schedulePendingHostRetry(ops);
}

export function readAntigravityCatalogCache(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
  ttlMs: number = ANTIGRAVITY_CATALOG_CACHE_TTL_MS,
  cwd?: string,
): AntigravityCatalogSnapshot | null {
  try {
    if (!Number.isFinite(ttlMs) || ttlMs <= 0) return null;
    const dir = catalogRootDirPath(env);
    if (!existsSync(dir)) return null;
    const rootDir = catalogRootDir(env);
    const hostKey = antigravityCatalogHostKey(command, env);
    const file = join(rootDir, `antigravity-catalog-${hostKey}.json`);
    if (!existsSync(file)) return null;
    const raw = object(readJson(file, MAX_CATALOG_FILE_BYTES));
    if (raw.version !== CATALOG_CACHE_VERSION) return null;
    let rev: number | undefined;
    if (raw.rev !== undefined) {
      const parsedRev = parsePositiveInt(raw.rev);
      if (parsedRev === null) return null;
      rev = parsedRev;
    }
    let epoch: string | undefined;
    if (raw.epoch !== undefined) {
      const parsedEpoch = parseEpoch(raw.epoch);
      if (parsedEpoch === null) return null;
      epoch = parsedEpoch;
    }
    let clearedRev: number | undefined;
    if (raw.clearedRev !== undefined) {
      const parsedClearedRev = parseNonNegInt(raw.clearedRev);
      if (parsedClearedRev === null) return null;
      clearedRev = parsedClearedRev;
    }
    const meta = readHostMetaRaw(rootDir, hostKey);
    if (meta && epoch !== undefined && epoch !== meta.epoch) return null;
    if (meta && meta.clearedRev > 0 && (rev === undefined || rev < meta.clearedRev)) return null;
    const at = parseTimestamp(raw.at);
    if (at === null) return null;
    const now = Date.now();
    const age = now - at;
    if (!Number.isFinite(age) || age < -MAX_CLOCK_SKEW_MS || age >= ttlMs) return null;
    const rawModels = array(raw.models);
    if (rawModels.length === 0 || rawModels.length > MAX_MODELS) return null;
    const models = rawModels.map(parseModel);
    const currentModel = string(raw.currentModel);
    const currentEffort = optionalString(raw.currentEffort);
    const active = models.find((m) => m.model === currentModel);
    if (!active) return null;
    const efforts = active.supportedReasoningEfforts.map((e) => e.reasoningEffort);
    if (efforts.length > 0 && !efforts.includes(currentEffort)) return null;
    if (efforts.length === 0 && currentEffort !== "") return null;
    let mode: SessionSetting | undefined;
    if (raw.mode !== undefined && raw.mode !== null) {
      mode = parseModeSetting(raw.mode);
      if (!mode) return null;
    }
    if (raw.plan !== undefined && raw.plan !== null && typeof raw.plan !== "string") return null;
    const plan = typeof raw.plan === "string" ? raw.plan.trim() || undefined : undefined;
    const skills = readAntigravitySkillsFile(
      rootDir,
      hostKey,
      cwd,
      now,
      ttlMs,
      meta,
      epoch,
      clearedRev,
    );
    return {
      models,
      currentModel,
      currentEffort,
      ...(mode ? { mode } : {}),
      ...(plan ? { plan } : {}),
      ...(skills ? { skills } : {}),
    };
  } catch {
    return null;
  }
}

export function writeAntigravityCatalogCache(
  command: readonly string[],
  snapshot: AntigravityCatalogSnapshot,
  env: NodeJS.ProcessEnv = process.env,
  cwd?: string,
  pinnedCwd?: PinnedCwdIdentity,
): void {
  if (snapshot.models.length === 0 || !snapshot.currentModel) return;
  try {
    const rootDir = catalogRootDir(env);
    const hostKey = antigravityCatalogHostKey(command, env);
    const validMode = snapshot.mode !== undefined ? parseModeSetting(snapshot.mode) : undefined;
    if (snapshot.mode !== undefined && !validMode) return;
    const plan = snapshot.plan?.trim() || undefined;
    const models = snapshot.models.slice(0, MAX_MODELS);
    let parsedSkillsInfo:
      | {
          fileName: string;
          cwdKey: string;
          cwdDev?: string | undefined;
          cwdIno?: string | undefined;
          cwdBirthtimeNs?: string | undefined;
          pinnedCwd?: PinnedCwdIdentity | undefined;
          skills: AntigravitySkillEntry[];
        }
      | undefined;
    if (snapshot.skills && snapshot.skills.length > 0) {
      const parsedSkills = parseSkills(snapshot.skills);
      if (parsedSkills.length > 0) {
        const target = resolveSkillsCwdTarget(cwd, pinnedCwd);
        if (target) {
          parsedSkillsInfo = {
            fileName: `antigravity-skills-${hostKey}-${sha256(target.cwdKey)}.json`,
            cwdKey: target.cwdKey,
            cwdDev: target.cwdDev,
            cwdIno: target.cwdIno,
            cwdBirthtimeNs: target.cwdBirthtimeNs,
            pinnedCwd: target.pinnedCwd,
            skills: parsedSkills,
          };
        }
      }
    }

    const seq = nextLocalOpSeq();
    const buildPending = (observedEpoch: string | undefined, observedRev: number) => {
      const catalog: PendingCatalogWrite = {
        observedEpoch,
        observedRev,
        seq,
        models,
        currentModel: snapshot.currentModel,
        currentEffort: snapshot.currentEffort,
        ...(validMode ? { mode: validMode } : {}),
        ...(plan ? { plan } : {}),
      };
      const skillsEntry = parsedSkillsInfo
        ? {
            fileName: parsedSkillsInfo.fileName,
            entry: {
              observedEpoch,
              observedRev,
              seq,
              cwdKey: parsedSkillsInfo.cwdKey,
              cwdDev: parsedSkillsInfo.cwdDev,
              cwdIno: parsedSkillsInfo.cwdIno,
              cwdBirthtimeNs: parsedSkillsInfo.cwdBirthtimeNs,
              pinnedCwd: parsedSkillsInfo.pinnedCwd,
              skills: parsedSkillsInfo.skills,
            },
          }
        : undefined;
      return { catalog, skillsEntry };
    };

    const unlock = tryAcquireHostLock(rootDir, hostKey);
    if (!unlock) {
      const observed = observeHostMeta(rootDir, hostKey);
      const { catalog, skillsEntry } = buildPending(observed.epoch, observed.rev);
      enqueuePendingWrite(rootDir, hostKey, catalog, skillsEntry);
      return;
    }
    const lockPath = hostLockPath(rootDir, hostKey);
    const merged: PendingHostOps = takePendingHostOps(lockPath) ?? {
      rootDir,
      hostKey,
      lockPath,
      timer: undefined,
      attempts: 0,
      skillsByFile: new Map(),
    };

    let otherHostCandidates = new Map<string, PruneCandidate[]>();
    try {
      const preMeta = readOrHealHostMetaLocked(rootDir, hostKey);
      const { catalog, skillsEntry } = buildPending(preMeta.epoch, preMeta.rev);
      mergePendingWrite(merged, catalog, skillsEntry);
      otherHostCandidates = executeHostOpsLocked(
        rootDir,
        hostKey,
        merged.clear,
        merged.catalog,
        merged.skillsByFile,
        preMeta,
      );
    } finally {
      unlock();
    }
    if (otherHostCandidates.size > 0) {
      pruneOtherHostFiles(rootDir, otherHostCandidates);
    }
  } catch {
    /* catalog cache persistence is strictly best-effort */
  }
}

export function writeAntigravitySkillsCache(
  command: readonly string[],
  skills: readonly AntigravitySkillEntry[],
  env: NodeJS.ProcessEnv = process.env,
  cwd?: string,
  pinnedCwd?: PinnedCwdIdentity,
): void {
  if (skills.length === 0) return;
  try {
    const rootDir = catalogRootDir(env);
    const hostKey = antigravityCatalogHostKey(command, env);
    const parsedSkills = parseSkills(skills);
    if (parsedSkills.length === 0) return;
    const target = resolveSkillsCwdTarget(cwd, pinnedCwd);
    if (!target) return;
    const fileName = `antigravity-skills-${hostKey}-${sha256(target.cwdKey)}.json`;
    const seq = nextLocalOpSeq();

    const unlock = tryAcquireHostLock(rootDir, hostKey);
    if (!unlock) {
      const observed = observeHostMeta(rootDir, hostKey);
      enqueuePendingWrite(rootDir, hostKey, undefined, {
        fileName,
        entry: {
          observedEpoch: observed.epoch,
          observedRev: observed.rev,
          seq,
          cwdKey: target.cwdKey,
          cwdDev: target.cwdDev,
          cwdIno: target.cwdIno,
          cwdBirthtimeNs: target.cwdBirthtimeNs,
          pinnedCwd: target.pinnedCwd,
          skills: parsedSkills,
        },
      });
      return;
    }
    const lockPath = hostLockPath(rootDir, hostKey);
    const merged: PendingHostOps = takePendingHostOps(lockPath) ?? {
      rootDir,
      hostKey,
      lockPath,
      timer: undefined,
      attempts: 0,
      skillsByFile: new Map(),
    };

    let otherHostCandidates = new Map<string, PruneCandidate[]>();
    try {
      const preMeta = readOrHealHostMetaLocked(rootDir, hostKey);
      mergePendingWrite(merged, undefined, {
        fileName,
        entry: {
          observedEpoch: preMeta.epoch,
          observedRev: preMeta.rev,
          seq,
          cwdKey: target.cwdKey,
          cwdDev: target.cwdDev,
          cwdIno: target.cwdIno,
          cwdBirthtimeNs: target.cwdBirthtimeNs,
          pinnedCwd: target.pinnedCwd,
          skills: parsedSkills,
        },
      });
      otherHostCandidates = executeHostOpsLocked(
        rootDir,
        hostKey,
        merged.clear,
        merged.catalog,
        merged.skillsByFile,
        preMeta,
      );
    } finally {
      unlock();
    }
    if (otherHostCandidates.size > 0) {
      pruneOtherHostFiles(rootDir, otherHostCandidates);
    }
  } catch {
    /* skills cache persistence is strictly best-effort */
  }
}

export function clearAntigravityCatalogCache(
  command: readonly string[],
  env: NodeJS.ProcessEnv = process.env,
): void {
  try {
    const dir = catalogRootDirPath(env);
    if (!existsSync(dir)) return;
    const hostKey = antigravityCatalogHostKey(command, env);
    const lockPath = hostLockPath(dir, hostKey);
    const seq = nextLocalOpSeq();

    const unlock = tryAcquireHostLock(dir, hostKey);
    if (!unlock) {
      const observed = observeHostMeta(dir, hostKey);
      const clear: PendingClear = {
        observedEpoch: observed.epoch,
        baseRev: observed.rev,
        seq,
      };
      enqueuePendingClear(dir, hostKey, clear);
      return;
    }
    const merged: PendingHostOps = takePendingHostOps(lockPath) ?? {
      rootDir: dir,
      hostKey,
      lockPath,
      timer: undefined,
      attempts: 0,
      skillsByFile: new Map(),
    };
    try {
      const preMeta = readOrHealHostMetaLocked(dir, hostKey);
      mergePendingClear(merged, {
        observedEpoch: preMeta.epoch,
        baseRev: preMeta.rev,
        seq,
      });
      executeHostOpsLocked(
        dir,
        hostKey,
        merged.clear,
        merged.catalog,
        merged.skillsByFile,
        preMeta,
      );
    } finally {
      unlock();
    }
  } catch {
    /* ignore missing or unwritable cache */
  }
}
